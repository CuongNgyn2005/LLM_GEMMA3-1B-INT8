/*
 * 8-lane VPU -> SPU Q8_0 scale/accumulate stream.
 * One accepted bundle carries up to eight row results for one Q8 block.
 * Scale RAM is read two rows/cycle through the existing two PARAM ports;
 * all valid rows then execute SPU_Q8_Scale_Accum in parallel.
 *
 * P2 and P3 bundles both enter an eight-entry FIFO, then one look-ahead slot
 * pipelines the four PARAM read pairs.  P2 packs {weight,activation} scales in
 * one PARAM entry.  P3 keeps only weight scales in PARAM and reads the common
 * activation scale from SCRATCH together with the first PARAM pair.
 *
 * Each lane keeps the last full 128-bit PARAM word it fetched, and one more
 * register keeps the last SCRATCH word, each tagged with job_id and word index.
 * A bundle takes the fast path only when every valid lane (and, for P3, the
 * SCRATCH word) hits; otherwise all reads are issued again.  Scales are always
 * selected from these registered words, never from live BRAM outputs.  The
 * words are dropped on reset/soft-reset, when a P3 job releases its bank, and
 * when the P2/P3 mode changes, so a job cannot consume an earlier job's scale.
 *
 * A ready look-ahead bundle can start the eight accumulators on the same edge
 * that it becomes the active bundle. If another FIFO entry exists, the
 * look-ahead slot is replaced on that handoff edge.
 *
 * Reset covers valid bits, state, pointers, counters and status only.  FIFO
 * entries (LUTRAM), look-ahead data, cached words and memory address/data are
 * qualified by a valid bit and have no reset.
 *
 * Timing rule: no clock may be added between a FIFO pop and the fourth PARAM
 * read request.  A bundle popped while a last_block bundle launches issues
 * that request one clock before the first SPU_OUT write on the same ports.
 */
`timescale 1ns/1ps

module SPU_VPU_Stream8 #(
    parameter integer AXI_DATA_WIDTH = 128,
    parameter integer WORD_DEPTH = 4096,
    parameter integer MAX_ROWS = 256
) (
    input  wire                         clk,
    input  wire                         resetn,
    input  wire                         soft_reset,
    input  wire                         command_busy,
    input  wire                         split_scale_enable,

    input  wire                         vpu_valid,
    output wire                         vpu_ready,
    input  wire [7:0]                   vpu_lane_valid,
    input  wire [8*32-1:0]              vpu_lane_data,
    input  wire [8*16-1:0]              vpu_lane_row,
    input  wire [8*32-1:0]              vpu_lane_scale_index,
    input  wire [15:0]                  vpu_block,
    input  wire [15:0]                  vpu_group_blocks,
    input  wire                         vpu_last_block,
    input  wire                         vpu_clear_accum,
    input  wire [31:0]                  vpu_job_id,
    input  wire                         vpu_bank,
    input  wire                         vpu_done,

    output reg                          mem0_en,
    output reg                          mem0_we,
    output reg  [1:0]                   mem0_region,
    output reg  [31:0]                  mem0_index,
    output reg  [AXI_DATA_WIDTH-1:0]    mem0_wdata,
    output wire [(AXI_DATA_WIDTH/8)-1:0] mem0_wstrb,
    input  wire [AXI_DATA_WIDTH-1:0]    mem0_rdata,

    output reg                          mem1_en,
    output reg                          mem1_we,
    output reg  [1:0]                   mem1_region,
    output reg  [31:0]                  mem1_index,
    output reg  [AXI_DATA_WIDTH-1:0]    mem1_wdata,
    output wire [(AXI_DATA_WIDTH/8)-1:0] mem1_wstrb,
    input  wire [AXI_DATA_WIDTH-1:0]    mem1_rdata,

    output reg                          mem3_scratch_en,
    output reg  [31:0]                  mem3_scratch_index,
    input  wire [AXI_DATA_WIDTH-1:0]    mem3_scratch_rdata,

    output reg                          p3_bank_lock_valid,
    output reg                          p3_bank_lock,

    output reg  [31:0]                  stream_count,
    output reg  [31:0]                  stream_done_count,
    output reg  [31:0]                  stream_drop_count,
    output reg  [31:0]                  stream_out_count,
    output reg  [31:0]                  stream_error_count,
    output reg  [31:0]                  stream_last_raw,
    output reg  [31:0]                  stream_last_meta,
    output reg  [31:0]                  stream_last_accum_lo,
    output reg  [31:0]                  stream_last_accum_hi,
    output reg  [31:0]                  stream_last_job,
    output reg  [31:0]                  stream_last_bank,
    output wire [31:0]                  stream_status,
    output reg  [31:0]                  stream_fifo_high_water,
    output reg  [31:0]                  stream_raw_stall_cycles,
    output reg  [31:0]                  stream_entry_done_count,
    output reg  [31:0]                  stream_final_write_count,
    output reg  [31:0]                  stream_p3_reject_count,
    output wire [31:0]                  stream_p3_status
);
    localparam [1:0] REGION_OUT = 2'd1;
    localparam [1:0] REGION_PARAM = 2'd2;
    localparam integer SCALE32_PER_WORD = AXI_DATA_WIDTH/32;
    localparam integer SCALE16_PER_WORD = AXI_DATA_WIDTH/16;
    localparam integer P3_BANK_WORD_DEPTH = WORD_DEPTH/2;
    localparam integer WORD_INDEX_WIDTH = $clog2(WORD_DEPTH);
    localparam [31:0] P2_ENTRY_DEPTH = WORD_DEPTH*SCALE32_PER_WORD;
    localparam [31:0] P3_ENTRY_DEPTH = P3_BANK_WORD_DEPTH*SCALE16_PER_WORD;

    localparam [2:0] S_IDLE     = 3'd0;
    localparam [2:0] S_WAIT     = 3'd4;
    localparam [2:0] S_WRITE    = 3'd5;

    localparam [2:0] PF_IDLE     = 3'd0;
    localparam [2:0] PF_READ     = 3'd1;
    localparam [2:0] PF_READY    = 3'd3;
    localparam [2:0] PF_CHECK    = 3'd5;
    localparam [2:0] PF_TAG      = 3'd6;

    reg [2:0] state_r;
    reg [1:0] pair_idx_r;
    reg [7:0] lane_valid_r;
    reg [15:0] row_r [0:7];
    reg last_block_r;
    reg p3_r;
    reg p3_done_seen_r;

    reg [2:0] prefetch_state_r;
    // PARAM pair of the current read request; the request is valid when
    // prefetch_req_valid_r is set.  The response pair follows it by one clock.
    reg [1:0] prefetch_pair_idx_r;
    reg prefetch_req_valid_r;
    reg [1:0] prefetch_rsp_pair_r;
    reg prefetch_rsp_valid_r;
    reg [7:0] prefetch_lane_valid_r;
    reg [7:0] prefetch_cache_lane_hit_r;
    reg prefetch_scratch_hit_r;
    reg signed [31:0] prefetch_raw_r [0:7];
    reg [15:0] prefetch_row_r [0:7];
    reg [WORD_INDEX_WIDTH-1:0] prefetch_scale_word_index_r [0:7];
    // Halfword position of the weight scale inside its PARAM word.
    reg [2:0] prefetch_scale_lane_r [0:7];
    reg [15:0] prefetch_act_scale_r [0:7];
    reg [15:0] prefetch_weight_scale_r [0:7];
    reg [2:0] prefetch_block_r;
    reg prefetch_last_block_r;
    reg prefetch_clear_accum_r;
    reg [31:0] prefetch_job_id_r;
    reg prefetch_p3_r;
    reg [WORD_INDEX_WIDTH-1:0] prefetch_scratch_word_index_r;

    // Per-lane PARAM word cache, shared by P2 and P3.  Tagging with job_id as
    // well as the word index prevents a later job that rewrites SPU_PARAM from
    // consuming a word retained by an earlier job.
    reg [7:0] p2_scale_cache_valid_r;
    reg [31:0] p2_scale_cache_job_r [0:7];
    reg [WORD_INDEX_WIDTH-1:0] p2_scale_cache_word_index_r [0:7];
    reg [AXI_DATA_WIDTH-1:0] p2_scale_cache_word_r [0:7];

    // One SCRATCH word holds the P3 activation scales of eight blocks.
    reg scratch_cache_valid_r;
    reg [31:0] scratch_cache_job_r;
    reg [WORD_INDEX_WIDTH-1:0] scratch_cache_word_index_r;
    reg [AXI_DATA_WIDTH-1:0] scratch_cache_word_r;
    reg split_scale_enable_d_r;

    // Match the VPU retirement burst so one complete eight-result burst can
    // be absorbed while the scale accumulators continue draining older work.
    reg [3:0] fifo_count_r;
    reg [2:0] fifo_wr_ptr_r;
    reg [2:0] fifo_rd_ptr_r;
    // Per-lane copies of fifo_rd_ptr_r.  They always hold the same value as the
    // master pointer; each copy can be placed beside the lane it selects.
    (* dont_touch = "true" *) reg [2:0] fifo_rd_ptr_data_r [0:7];
    (* dont_touch = "true" *) reg [2:0] fifo_rd_ptr_scale_r [0:7];
    localparam integer FIFO_VALUE_WIDTH = 16 + 32;
    localparam integer FIFO_SCALE_WIDTH = WORD_INDEX_WIDTH + 3;
    localparam integer FIFO_META_WIDTH  = 8 + 1 + 1 + 32 + 1 + 3 + WORD_INDEX_WIDTH;
    (* ram_style = "distributed" *) reg [FIFO_META_WIDTH-1:0] fifo_meta [0:7];
    wire [8*FIFO_VALUE_WIDTH-1:0] fifo_value_out;
    wire [8*FIFO_SCALE_WIDTH-1:0] fifo_scale_out;
    wire [FIFO_META_WIDTH-1:0]    fifo_meta_out = fifo_meta[fifo_rd_ptr_r];

    wire [7:0] accum_busy;
    wire [7:0] accum_entry_done;
    // Each lane holds its last final value until its next final entry, so the
    // four-clock SPU_OUT write sequence reads it directly.
    wire [8*64-1:0] accum_out_q16_bus;
    wire [7:0] accum_error;

    function [3:0] popcount8;
        input [7:0] v;
        integer k;
        begin
            popcount8 = 4'd0;
            for (k = 0; k < 8; k = k + 1)
                popcount8 = popcount8 + v[k];
        end
    endfunction

    function [2:0] highest_lane;
        input [7:0] v;
        integer k;
        begin
            highest_lane = 3'd0;
            for (k = 0; k < 8; k = k + 1)
                if (v[k]) highest_lane = k[2:0];
        end
    endfunction

    integer vi;
    reg bundle_index_ok;
    reg [31:0] idx_tmp;
    always @* begin
        bundle_index_ok = (vpu_lane_valid != 8'd0) &&
                          (vpu_group_blocks != 16'd0) &&
                          (vpu_block < vpu_group_blocks);
        for (vi = 0; vi < 8; vi = vi + 1) begin
            idx_tmp = vpu_lane_scale_index[32*vi +: 32];
            if (vpu_lane_valid[vi]) begin
                if (vpu_lane_row[16*vi +: 16] >= MAX_ROWS)
                    bundle_index_ok = 1'b0;
                if (!split_scale_enable && (idx_tmp >= P2_ENTRY_DEPTH))
                    bundle_index_ok = 1'b0;
                if (split_scale_enable && (idx_tmp >= P3_ENTRY_DEPTH))
                    bundle_index_ok = 1'b0;
            end
        end
        if (split_scale_enable &&
            ((WORD_DEPTH < 2) || ((WORD_DEPTH & 1) != 0) ||
             ((vpu_block >> 3) >= P3_BANK_WORD_DEPTH)))
            bundle_index_ok = 1'b0;
    end

    // Fast-path qualification is all-or-nothing for the FIFO head.  This keeps
    // the miss path a fixed four-pair protocol inside one x8 atomic bundle.
    // Register each lane's tag comparison before the all-lane decision.
    wire prefetch_scale_cache_hit = (&prefetch_cache_lane_hit_r) &&
                                    prefetch_scratch_hit_r &&
                                    (prefetch_lane_valid_r != 8'd0);

    wire bank_mismatch = split_scale_enable && p3_bank_lock_valid &&
                         (vpu_bank != p3_bank_lock);
    wire fifo_empty = (fifo_count_r == 4'd0);
    wire fifo_full = (fifo_count_r == 4'd8);
    wire prefetch_empty = (prefetch_state_r == PF_IDLE);
    wire prefetch_ready = (prefetch_state_r == PF_READY);

    wire all_accum_idle = ((accum_busy & lane_valid_r) == 8'd0);
    wire all_accum_done = ((accum_entry_done | ~lane_valid_r) == 8'hff);
    wire any_accum_error = |(accum_error & lane_valid_r);

    // P2 and P3 consume a completed look-ahead bundle directly into the eight
    // accumulator inputs.  The accumulator captures those prefetch registers
    // on this edge while the active metadata registers are updated in parallel.
    wire prefetch_launch = prefetch_ready &&
                           (((state_r == S_IDLE) && all_accum_idle) ||
                            ((state_r == S_WAIT) && all_accum_done &&
                             !last_block_r));
    wire prefetch_slot_open = prefetch_empty || prefetch_launch;

    wire fifo_prefetch_pop = prefetch_slot_open &&
                             !command_busy && !fifo_empty &&
                             ((state_r == S_IDLE) ||
                              ((state_r == S_WAIT) && !last_block_r) ||
                              ((state_r == S_WRITE) && (pair_idx_r == 2'd3)));

    // At full occupancy, a pop frees space for acceptance on the next cycle.
    // Avoid the wide prefetch/launch lookahead on the upstream ready path.
    // After the owner of a P3 bank reports done, the next job stays outside
    // until that bank lock is released.
    assign vpu_ready = resetn && !command_busy && !fifo_full && !bank_mismatch &&
                       !(split_scale_enable && p3_done_seen_r);
    wire vpu_fire = vpu_valid && vpu_ready;
    wire fifo_push = vpu_fire && bundle_index_ok;
    wire [3:0] accepted_lanes = popcount8(vpu_lane_valid);
    wire [2:0] tail_lane = highest_lane(vpu_lane_valid);

    wire stream_engine_idle = (state_r == S_IDLE) && fifo_empty && prefetch_empty;
    wire p3_release_w = p3_bank_lock_valid && p3_done_seen_r && stream_engine_idle;
    wire prefetch_mem_available = (state_r != S_WRITE);

    // PARAM read sequence: pair 0 leaves PF_CHECK on a miss, pairs 1-3 follow
    // in PF_READ.
    wire read_first = (prefetch_state_r == PF_CHECK) && !prefetch_scale_cache_hit;
    wire read_active = (prefetch_state_r == PF_READ) && prefetch_mem_available;
    wire read_done = read_active && prefetch_rsp_valid_r &&
                     (prefetch_rsp_pair_r == 2'd3);
    wire read_next = read_active && !read_done && prefetch_req_valid_r &&
                     (prefetch_pair_idx_r != 2'd3);
    wire [1:0] read_pair = (prefetch_state_r == PF_READ) ?
                           (prefetch_pair_idx_r + 2'd1) : 2'd0;
    wire cache_fill = read_active && prefetch_rsp_valid_r;

    // SPU_OUT write sequence: pair 0 leaves S_WAIT with the last block, pairs
    // 1-3 follow in S_WRITE.  A write owns both memory ports.
    wire write_first = (state_r == S_WAIT) && all_accum_done && last_block_r;
    wire write_issue = write_first ||
                       ((state_r == S_WRITE) && (pair_idx_r != 2'd3));
    wire [1:0] write_pair = (state_r == S_WRITE) ? (pair_idx_r + 2'd1) : 2'd0;

    // One SPU_OUT entry: {row result Q16.16 (64 bits), row (16 bits)}.
    assign mem0_wstrb = 16'h03ff;
    assign mem1_wstrb = 16'h03ff;

    assign stream_status[0] = stream_engine_idle;
    assign stream_status[1] = stream_engine_idle;
    assign stream_status[2] = all_accum_idle;
    assign stream_status[3] = (state_r != S_WRITE);
    assign stream_status[4] = stream_engine_idle && all_accum_idle;
    assign stream_status[5] = p3_bank_lock_valid;
    assign stream_status[6] = p3_bank_lock;
    assign stream_status[31:7] = 25'd0;
    assign stream_p3_status = {24'd0,split_scale_enable,p3_done_seen_r,
                               p3_bank_lock,p3_bank_lock_valid,p3_r,
                               1'b0,stream_engine_idle,stream_engine_idle};

    genvar gi;
    generate
        for (gi = 0; gi < 8; gi = gi + 1) begin : GEN_ACCUM8
            (* keep = "true" *) wire resetn_local;
            wire launch_prefetch_lane = prefetch_launch &&
                                        prefetch_lane_valid_r[gi];
            // A stream soft reset aborts the complete transaction, including
            // arithmetic already accepted by a lane accumulator.  Resetting
            // only the FIFO/FSM clears lane_valid_r and can otherwise expose a
            // false-quiescent status while the accumulator is still busy.
            assign resetn_local = resetn && !soft_reset;
            SPU_Q8_Scale_Accum #(
                .ROW_ID_WIDTH(16), .MAX_ROWS(MAX_ROWS),
                .ACC_WIDTH(64), .FIXED_FRAC_BITS(16)
            ) u_accum (
                .clk(clk),
                .resetn(resetn_local),
                // The accumulator samples these operands only when start=1.
                .start(launch_prefetch_lane),
                .raw_in(prefetch_raw_r[gi]),
                .act_scale_fp16(prefetch_act_scale_r[gi]),
                .weight_scale_fp16(prefetch_weight_scale_r[gi]),
                .row_id(prefetch_row_r[gi]),
                .clear_accum(prefetch_clear_accum_r),
                .last_block(prefetch_last_block_r),
                .busy(accum_busy[gi]), .entry_done(accum_entry_done[gi]),
                .out_valid(), .out_row_id(),
                .out_accum_q16(accum_out_q16_bus[64*gi +: 64]),
                .error(accum_error[gi]), .error_code()
            );
        end
    endgenerate

    // -------------------------------------------------------------------------
    // FIFO storage
    // -------------------------------------------------------------------------
    // Ghi vào ô đuôi FIFO đang trống; gói lỗi không được công bố.
    // Chỉ fifo_push mới cập nhật con trỏ và số lượng phần tử hợp lệ.
    wire [WORD_INDEX_WIDTH-1:0] vpu_bank_base =
        (split_scale_enable && vpu_bank) ? P3_BANK_WORD_DEPTH : 0;
    generate
        for (gi = 0; gi < 8; gi = gi + 1) begin : GEN_FIFO_LANE
            (* ram_style = "distributed" *) reg [FIFO_VALUE_WIDTH-1:0] value_mem [0:7];
            (* ram_style = "distributed" *) reg [FIFO_SCALE_WIDTH-1:0] scale_mem [0:7];
            wire [31:0] scale_index = vpu_lane_scale_index[32*gi +: 32];
            wire [WORD_INDEX_WIDTH-1:0] word_index =
                split_scale_enable ? (scale_index >> 3) : (scale_index >> 2);
            wire [2:0] halfword = split_scale_enable ? scale_index[2:0] :
                                                       {scale_index[1:0], 1'b1};
            always @(posedge clk) begin
                if (vpu_fire) begin
                    value_mem[fifo_wr_ptr_r] <= {vpu_lane_row[16*gi +: 16],
                                                 vpu_lane_data[32*gi +: 32]};
                    scale_mem[fifo_wr_ptr_r] <= {vpu_bank_base + word_index, halfword};
                end
            end
            assign fifo_value_out[FIFO_VALUE_WIDTH*gi +: FIFO_VALUE_WIDTH] =
                value_mem[fifo_rd_ptr_data_r[gi]];
            assign fifo_scale_out[FIFO_SCALE_WIDTH*gi +: FIFO_SCALE_WIDTH] =
                scale_mem[fifo_rd_ptr_scale_r[gi]];
        end
    endgenerate

    // SCRATCH word of this block's activation scale; used by P3 entries only.
    wire [WORD_INDEX_WIDTH-1:0] vpu_scratch_word_index =
        vpu_bank_base + (vpu_block >> 3);
    always @(posedge clk) begin
        if (vpu_fire)
            fifo_meta[fifo_wr_ptr_r] <= {vpu_lane_valid, vpu_last_block,
                                         vpu_clear_accum, vpu_job_id,
                                         split_scale_enable, vpu_block[2:0],
                                         vpu_scratch_word_index};
    end

    // -------------------------------------------------------------------------
    // Data registers, no reset
    // -------------------------------------------------------------------------
    integer i;
    always @(posedge clk) begin
        // A pop may fill an empty look-ahead slot or replace a slot that is
        // being launched this cycle.  The accumulators and row_r then still
        // take the old bundle, so launch plus refill preserves FIFO order.
        if (fifo_prefetch_pop) begin
            for (i = 0; i < 8; i = i + 1) begin
                {prefetch_row_r[i], prefetch_raw_r[i]} <=
                    fifo_value_out[FIFO_VALUE_WIDTH*i +: FIFO_VALUE_WIDTH];
                {prefetch_scale_word_index_r[i], prefetch_scale_lane_r[i]} <=
                    fifo_scale_out[FIFO_SCALE_WIDTH*i +: FIFO_SCALE_WIDTH];
            end
            {prefetch_last_block_r, prefetch_clear_accum_r, prefetch_job_id_r,
             prefetch_p3_r, prefetch_block_r, prefetch_scratch_word_index_r} <=
                fifo_meta_out[FIFO_META_WIDTH-9:0];
        end

        if (prefetch_launch)
            for (i = 0; i < 8; i = i + 1)
                row_r[i] <= prefetch_row_r[i];

        for (i = 0; i < 8; i = i + 1) begin
            // Even lanes are read on port 0, odd lanes on port 1.
            if (cache_fill && prefetch_lane_valid_r[i] &&
                (prefetch_rsp_pair_r == i[2:1])) begin
                p2_scale_cache_job_r[i] <= prefetch_job_id_r;
                p2_scale_cache_word_index_r[i] <= prefetch_scale_word_index_r[i];
                p2_scale_cache_word_r[i] <= i[0] ? mem1_rdata : mem0_rdata;
            end

            // PF_CHECK uses the selected scales.  They stay stable in PF_READY,
            // because the slot and the cached words do not change there.
            prefetch_weight_scale_r[i] <=
                p2_scale_cache_word_r[i][16*prefetch_scale_lane_r[i] +: 16];
            prefetch_act_scale_r[i] <= prefetch_p3_r ?
                scratch_cache_word_r[16*prefetch_block_r +: 16] :
                p2_scale_cache_word_r[i][16*{prefetch_scale_lane_r[i][2:1],1'b0} +: 16];
        end

        // SCRATCH is requested together with PARAM pair 0.
        if (cache_fill && prefetch_p3_r && (prefetch_rsp_pair_r == 2'd0)) begin
            scratch_cache_job_r <= prefetch_job_id_r;
            scratch_cache_word_index_r <= prefetch_scratch_word_index_r;
            scratch_cache_word_r <= mem3_scratch_rdata;
        end

        mem0_index <= write_issue ? {16'd0, row_r[{write_pair,1'b0}]} :
                                    prefetch_scale_word_index_r[{read_pair,1'b0}];
        mem1_index <= write_issue ? {16'd0, row_r[{write_pair,1'b1}]} :
                                    prefetch_scale_word_index_r[{read_pair,1'b1}];
        mem3_scratch_index <= prefetch_scratch_word_index_r;
        mem0_wdata <= {{(AXI_DATA_WIDTH-80){1'b0}},
                       accum_out_q16_bus[64*{write_pair,1'b0} +: 64],
                       row_r[{write_pair,1'b0}]};
        mem1_wdata <= {{(AXI_DATA_WIDTH-80){1'b0}},
                       accum_out_q16_bus[64*{write_pair,1'b1} +: 64],
                       row_r[{write_pair,1'b1}]};
    end

    // -------------------------------------------------------------------------
    // Control, counters and status
    // -------------------------------------------------------------------------
    integer ci;
    always @(posedge clk) begin
        if (!resetn || soft_reset) begin
            state_r <= S_IDLE;
            pair_idx_r <= 2'd0;
            lane_valid_r <= 8'd0;
            last_block_r <= 1'b0;
            p3_r <= 1'b0;
            p3_done_seen_r <= 1'b0;
            p3_bank_lock_valid <= 1'b0; p3_bank_lock <= 1'b0;
            stream_count <= 32'd0; stream_done_count <= 32'd0;
            stream_drop_count <= 32'd0; stream_out_count <= 32'd0;
            stream_error_count <= 32'd0; stream_last_raw <= 32'd0;
            stream_last_meta <= 32'd0; stream_last_accum_lo <= 32'd0;
            stream_last_accum_hi <= 32'd0; stream_last_job <= 32'd0;
            stream_last_bank <= 32'd0; stream_fifo_high_water <= 32'd0;
            stream_raw_stall_cycles <= 32'd0;
            stream_entry_done_count <= 32'd0;
            stream_final_write_count <= 32'd0;
            stream_p3_reject_count <= 32'd0;
            fifo_count_r <= 4'd0; fifo_wr_ptr_r <= 3'd0; fifo_rd_ptr_r <= 3'd0;
            for (ci = 0; ci < 8; ci = ci + 1) begin
                fifo_rd_ptr_data_r[ci] <= 3'd0;
                fifo_rd_ptr_scale_r[ci] <= 3'd0;
            end
            prefetch_state_r <= PF_IDLE;
            prefetch_pair_idx_r <= 2'd0;
            prefetch_req_valid_r <= 1'b0;
            prefetch_rsp_pair_r <= 2'd0;
            prefetch_rsp_valid_r <= 1'b0;
            prefetch_lane_valid_r <= 8'd0;
            prefetch_cache_lane_hit_r <= 8'd0;
            prefetch_scratch_hit_r <= 1'b0;
            p2_scale_cache_valid_r <= 8'd0;
            scratch_cache_valid_r <= 1'b0;
            split_scale_enable_d_r <= 1'b0;
            mem0_en <= 1'b0; mem0_we <= 1'b0; mem0_region <= REGION_PARAM;
            mem1_en <= 1'b0; mem1_we <= 1'b0; mem1_region <= REGION_PARAM;
            mem3_scratch_en <= 1'b0;
        end else begin
            split_scale_enable_d_r <= split_scale_enable;

            mem0_en <= write_issue ? lane_valid_r[{write_pair,1'b0}] :
                       ((read_first || read_next) && prefetch_lane_valid_r[{read_pair,1'b0}]);
            mem1_en <= write_issue ? lane_valid_r[{write_pair,1'b1}] :
                       ((read_first || read_next) && prefetch_lane_valid_r[{read_pair,1'b1}]);
            mem0_we <= write_issue && lane_valid_r[{write_pair,1'b0}];
            mem1_we <= write_issue && lane_valid_r[{write_pair,1'b1}];
            mem0_region <= write_issue ? REGION_OUT : REGION_PARAM;
            mem1_region <= write_issue ? REGION_OUT : REGION_PARAM;
            mem3_scratch_en <= read_first && prefetch_p3_r;

            if (vpu_valid && !vpu_ready)
                stream_raw_stall_cycles <= stream_raw_stall_cycles + 32'd1;
            if (vpu_done) begin
                stream_done_count <= stream_done_count + 32'd1;
                if (p3_bank_lock_valid) p3_done_seen_r <= 1'b1;
            end

            if (vpu_fire && !bundle_index_ok) begin
                stream_drop_count <= stream_drop_count + accepted_lanes;
                stream_error_count <= stream_error_count + accepted_lanes;
                if (split_scale_enable)
                    stream_p3_reject_count <= stream_p3_reject_count + accepted_lanes;
            end else if (fifo_push) begin
                fifo_wr_ptr_r <= fifo_wr_ptr_r + 3'd1;
                stream_count <= stream_count + accepted_lanes;
                stream_last_raw <= vpu_lane_data[32*tail_lane +: 32];
                stream_last_meta <= {vpu_clear_accum,vpu_last_block,
                                     vpu_block[13:0],vpu_lane_row[16*tail_lane +: 16]};
                stream_last_job <= vpu_job_id;
                stream_last_bank <= {31'd0,vpu_bank};
                if (!fifo_prefetch_pop &&
                    (stream_fifo_high_water < {28'd0,(fifo_count_r + 4'd1)}))
                    stream_fifo_high_water <= {28'd0,(fifo_count_r + 4'd1)};
                if (split_scale_enable && !p3_bank_lock_valid) begin
                    p3_bank_lock_valid <= 1'b1;
                    p3_bank_lock <= vpu_bank;
                end
            end

            case ({fifo_push, fifo_prefetch_pop})
                2'b10: fifo_count_r <= fifo_count_r + 4'd1;
                2'b01: fifo_count_r <= fifo_count_r - 4'd1;
                default: fifo_count_r <= fifo_count_r;
            endcase
            if (fifo_prefetch_pop) begin
                fifo_rd_ptr_r <= fifo_rd_ptr_r + 3'd1;
                for (ci = 0; ci < 8; ci = ci + 1) begin
                    fifo_rd_ptr_data_r[ci] <= fifo_rd_ptr_data_r[ci] + 3'd1;
                    fifo_rd_ptr_scale_r[ci] <= fifo_rd_ptr_scale_r[ci] + 3'd1;
                end
                prefetch_lane_valid_r <= fifo_meta_out[FIFO_META_WIDTH-1 -: 8];
            end

            case (prefetch_state_r)
                PF_TAG: begin
                    for (ci = 0; ci < 8; ci = ci + 1)
                        prefetch_cache_lane_hit_r[ci] <=
                            !prefetch_lane_valid_r[ci] ||
                            (p2_scale_cache_valid_r[ci] &&
                             (p2_scale_cache_job_r[ci] == prefetch_job_id_r) &&
                             (p2_scale_cache_word_index_r[ci] ==
                              prefetch_scale_word_index_r[ci]));
                    prefetch_scratch_hit_r <= !prefetch_p3_r ||
                        (scratch_cache_valid_r &&
                         (scratch_cache_job_r == prefetch_job_id_r) &&
                         (scratch_cache_word_index_r == prefetch_scratch_word_index_r));
                    prefetch_state_r <= PF_CHECK;
                end

                PF_CHECK: begin
                    prefetch_req_valid_r <= read_first;
                    prefetch_state_r <= read_first ? PF_READ : PF_READY;
                end

                PF_READ: if (read_active) begin
                    if (cache_fill) begin
                        for (ci = 0; ci < 8; ci = ci + 1)
                            if (prefetch_lane_valid_r[ci] &&
                                (prefetch_rsp_pair_r == ci[2:1]))
                                p2_scale_cache_valid_r[ci] <= 1'b1;
                        if (prefetch_p3_r && (prefetch_rsp_pair_r == 2'd0))
                            scratch_cache_valid_r <= 1'b1;
                    end

                    prefetch_req_valid_r <= read_next;
                    prefetch_rsp_valid_r <= prefetch_req_valid_r && !read_done;
                    prefetch_rsp_pair_r <= prefetch_pair_idx_r;
                    if (read_next)
                        prefetch_pair_idx_r <= read_pair;
                    if (read_done) begin
                        prefetch_pair_idx_r <= 2'd0;
                        // Every valid lane is cached now; select from there.
                        prefetch_cache_lane_hit_r <= 8'hff;
                        prefetch_scratch_hit_r <= 1'b1;
                        prefetch_state_r <= PF_CHECK;
                    end
                end
                default: begin end
            endcase

            // Every cached word belongs to the job that just released its bank
            // or to the previous P2/P3 mode.  Must stay after the prefetch case.
            if (p3_release_w || (split_scale_enable != split_scale_enable_d_r)) begin
                p2_scale_cache_valid_r <= 8'd0;
                scratch_cache_valid_r <= 1'b0;
            end
            if (p3_release_w) begin
                p3_bank_lock_valid <= 1'b0;
                p3_done_seen_r <= 1'b0;
            end

            case (state_r)
                S_IDLE: state_r <= S_IDLE;

                S_WAIT: if (all_accum_done) begin
                    stream_entry_done_count <= stream_entry_done_count + popcount8(lane_valid_r);
                    if (any_accum_error)
                        stream_error_count <= stream_error_count + popcount8(accum_error & lane_valid_r);
                    state_r <= last_block_r ? S_WRITE : S_IDLE;
                end

                S_WRITE: begin
                    // The write issued on the previous edge is on the ports now.
                    stream_out_count <= stream_out_count + {1'b0,mem0_we} + {1'b0,mem1_we};
                    stream_final_write_count <= stream_final_write_count +
                                                {1'b0,mem0_we} + {1'b0,mem1_we};
                    if (mem1_we)
                        {stream_last_accum_hi, stream_last_accum_lo} <= mem1_wdata[79:16];
                    else if (mem0_we)
                        {stream_last_accum_hi, stream_last_accum_lo} <= mem0_wdata[79:16];
                    pair_idx_r <= write_pair;
                    if (pair_idx_r == 2'd3)
                        state_r <= S_IDLE;
                end

                default: state_r <= S_IDLE;
            endcase

            // Must stay after the S_WAIT case: a launch keeps the FSM in S_WAIT.
            if (prefetch_launch) begin
                lane_valid_r <= prefetch_lane_valid_r;
                last_block_r <= prefetch_last_block_r;
                p3_r <= prefetch_p3_r;
                state_r <= S_WAIT;
                prefetch_state_r <= PF_IDLE;
            end
            if (fifo_prefetch_pop)
                prefetch_state_r <= PF_TAG;
        end
    end
endmodule
