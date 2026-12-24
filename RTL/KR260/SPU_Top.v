/*
 *-----------------------------------------------------------------------------
 * Module      : SPU_Top
 * Description : Top-level Scalar Processing Unit wrapper.
 *
 * SPU_Top is integrated below AXI4_Mapping, next to the existing VPU/GEMV
 * core.  It exposes a small command interface, local memory windows, status,
 * and capability bits.  SPU commands are the FP32 modes of TASK exp1
 * (RMSNORM_MUL, ROPE_NEOX, SOFTMAX, GEGLU) run by SPU_Controller on SPU_IN
 * and the SPU windows of SPU_Memory (INB, OUT, ROPE, MASK, GELU).
 * SPU_VPU_Stream8 scales and accumulates the raw INT32 results of the GEMV
 * core, eight rows per transfer, and writes the rows to SPU_OUT.
 *-----------------------------------------------------------------------------
 */

`timescale 1ns/1ps

module SPU_Top #(
    parameter integer AXI_DATA_WIDTH = 128,
    parameter integer WORD_DEPTH     = 4096,
    parameter integer SCALE_ACCUM_ROWS = 256
) (
    input  wire                              clk,
    input  wire                              resetn,

    input  wire                              spu_start,
    input  wire                              spu_clear_done,
    input  wire                              spu_soft_reset,
    input  wire [7:0]                        spu_mode,
    input  wire [31:0]                       spu_len,
    input  wire [31:0]                       spu_aux0,
    input  wire [31:0]                       spu_aux1,
    input  wire [31:0]                       spu_aux2,

    output wire                              spu_busy,
    output wire                              spu_done,
    output wire                              spu_error,
    output wire [7:0]                        spu_error_code,
    output wire [31:0]                       spu_caps,

    // P3 is opt-in.  When clear, the P2 packed {weight,activation} scale
    // entry ABI is byte-for-byte and cycle-for-cycle unchanged.
    input  wire                              stream_split_scale_enable,

    input  wire                              vpu_raw_valid,
    output wire                              vpu_raw_ready,
    input  wire [15:0]                       vpu_raw_block,
    input  wire [15:0]                       vpu_raw_group_blocks,
    input  wire                              vpu_raw_last_block,
    input  wire                              vpu_raw_clear_accum,
    input  wire [31:0]                       vpu_raw_job_id,
    input  wire                              vpu_raw_bank,
    input  wire                              vpu_raw_done,
    input  wire [7:0]                        vpu_raw_lane_valid,
    input  wire [8*32-1:0]                   vpu_raw_lane_data,
    input  wire [8*16-1:0]                   vpu_raw_lane_row,
    input  wire [8*32-1:0]                   vpu_raw_lane_scale_index,
    output wire [31:0]                       vpu_stream_count,
    output wire [31:0]                       vpu_stream_done_count,
    output wire [31:0]                       vpu_stream_drop_count,
    output wire [31:0]                       vpu_stream_out_count,
    output wire [31:0]                       vpu_stream_error_count,
    output wire [31:0]                       vpu_stream_last_raw,
    output wire [31:0]                       vpu_stream_last_meta,
    output wire [31:0]                       vpu_stream_last_accum_lo,
    output wire [31:0]                       vpu_stream_last_accum_hi,
    output wire [31:0]                       vpu_stream_last_job,
    output wire [31:0]                       vpu_stream_last_bank,
    // Read-only stream ownership status.  This is consumed by the host before
    // it overwrites SPU_PARAM or drains SPU_OUT for a new P2 tile.
    output wire [31:0]                       vpu_stream_status,
    output wire [31:0]                       vpu_stream_fifo_high_water,
    output wire [31:0]                       vpu_stream_raw_stall_cycles,
    output wire [31:0]                       vpu_stream_entry_done_count,
    output wire [31:0]                       vpu_stream_final_write_count,
    output wire [31:0]                       vpu_stream_p3_reject_count,
    output wire [31:0]                       vpu_stream_p3_status,

    input  wire                              mm_wr_en,
    input  wire [1:0]                        mm_wr_region,
    input  wire [31:0]                       mm_wr_index,
    input  wire [AXI_DATA_WIDTH-1:0]         mm_wr_data,
    input  wire [(AXI_DATA_WIDTH/8)-1:0]     mm_wr_strb,

    input  wire                              mm_rd_en,
    input  wire [1:0]                        mm_rd_region,
    input  wire [31:0]                       mm_rd_index,
    output wire [AXI_DATA_WIDTH-1:0]         mm_rd_data,
    output wire                              mm_rd_valid,
    output wire                              mm_rd_error,

    // SPU FP32 windows (0x400000-0x44FFFF): region 0 INB, 1 OUT, 2 ROPE,
    // 3 MASK, 4 GELU; index = 128-bit word inside the window.
    input  wire                              mm2_wr_en,
    input  wire [2:0]                        mm2_wr_region,
    input  wire [12:0]                       mm2_wr_index,
    input  wire [127:0]                      mm2_wr_data,
    input  wire [15:0]                       mm2_wr_strb,

    input  wire                              mm2_rd_en,
    input  wire [2:0]                        mm2_rd_region,
    input  wire [12:0]                       mm2_rd_index,
    output wire [127:0]                      mm2_rd_data,
    output wire                              mm2_rd_valid,
    output wire                              mm2_rd_error
);

    wire                              ctrl_mem_en;
    wire [31:0]                       ctrl_mem_index;
    wire [AXI_DATA_WIDTH-1:0]         core_mem_rdata;
    wire [AXI_DATA_WIDTH-1:0]         bundle8_param_core_rdata;
    wire [AXI_DATA_WIDTH-1:0]         bundle8_param_mm_rdata;
    localparam [31:0] WORD_DEPTH_32 = WORD_DEPTH;
    localparam [15:0] WORD_DEPTH_16 = WORD_DEPTH_32[15:0];
    localparam integer LOCAL_MEM_ADDR_WIDTH = (WORD_DEPTH <= 1) ? 1 : $clog2(WORD_DEPTH);

    // The stream reads weight scales from the two PARAM ports and activation
    // scales from the independent SCRATCH port.
    wire [AXI_DATA_WIDTH-1:0] core_mem3_rdata;
    wire mm_wr_rejected;

    wire b8_mem0_en, b8_mem0_we, b8_mem1_en, b8_mem1_we, b8_mem3_en;
    wire [1:0] b8_mem0_region, b8_mem1_region;
    wire [31:0] b8_mem0_index, b8_mem1_index, b8_mem3_index;
    wire [31:0] b8_mem0_local_index = {{(32-LOCAL_MEM_ADDR_WIDTH){1'b0}},
                                        b8_mem0_index[LOCAL_MEM_ADDR_WIDTH-1:0]};
    wire [31:0] b8_mem1_local_index = {{(32-LOCAL_MEM_ADDR_WIDTH){1'b0}},
                                        b8_mem1_index[LOCAL_MEM_ADDR_WIDTH-1:0]};
    wire [AXI_DATA_WIDTH-1:0] b8_mem0_wdata, b8_mem1_wdata;
    wire [(AXI_DATA_WIDTH/8)-1:0] b8_mem0_wstrb, b8_mem1_wstrb;
    wire b8_lock_valid, b8_lock_bank;
    wire [31:0] b8_count,b8_done_count,b8_drop_count,b8_out_count,b8_error_count;
    wire [31:0] b8_last_raw,b8_last_meta,b8_last_accum_lo,b8_last_accum_hi,b8_last_job,b8_last_bank;
    wire [31:0] b8_status,b8_high_water,b8_stall_cycles,b8_entry_done_count,b8_final_write_count,b8_p3_reject_count,b8_p3_status;

    SPU_VPU_Stream8 #(.AXI_DATA_WIDTH(AXI_DATA_WIDTH), .WORD_DEPTH(WORD_DEPTH), .MAX_ROWS(SCALE_ACCUM_ROWS)) u_vpu_stream8 (
        .clk(clk), .resetn(resetn), .soft_reset(spu_soft_reset), .command_busy(spu_busy),
        .split_scale_enable(stream_split_scale_enable),
        .vpu_valid(vpu_raw_valid), .vpu_ready(vpu_raw_ready), .vpu_lane_valid(vpu_raw_lane_valid),
        .vpu_lane_data(vpu_raw_lane_data), .vpu_lane_row(vpu_raw_lane_row), .vpu_lane_scale_index(vpu_raw_lane_scale_index),
        .vpu_block(vpu_raw_block), .vpu_group_blocks(vpu_raw_group_blocks), .vpu_last_block(vpu_raw_last_block),
        .vpu_clear_accum(vpu_raw_clear_accum), .vpu_job_id(vpu_raw_job_id), .vpu_bank(vpu_raw_bank), .vpu_done(vpu_raw_done),
        .mem0_en(b8_mem0_en), .mem0_we(b8_mem0_we), .mem0_region(b8_mem0_region), .mem0_index(b8_mem0_index), .mem0_wdata(b8_mem0_wdata), .mem0_wstrb(b8_mem0_wstrb), .mem0_rdata(bundle8_param_core_rdata),
        .mem1_en(b8_mem1_en), .mem1_we(b8_mem1_we), .mem1_region(b8_mem1_region), .mem1_index(b8_mem1_index), .mem1_wdata(b8_mem1_wdata), .mem1_wstrb(b8_mem1_wstrb), .mem1_rdata(bundle8_param_mm_rdata),
        .mem3_scratch_en(b8_mem3_en), .mem3_scratch_index(b8_mem3_index), .mem3_scratch_rdata(core_mem3_rdata),
        .p3_bank_lock_valid(b8_lock_valid), .p3_bank_lock(b8_lock_bank),
        .stream_count(b8_count), .stream_done_count(b8_done_count), .stream_drop_count(b8_drop_count), .stream_out_count(b8_out_count), .stream_error_count(b8_error_count),
        .stream_last_raw(b8_last_raw), .stream_last_meta(b8_last_meta), .stream_last_accum_lo(b8_last_accum_lo), .stream_last_accum_hi(b8_last_accum_hi), .stream_last_job(b8_last_job), .stream_last_bank(b8_last_bank),
        .stream_status(b8_status), .stream_fifo_high_water(b8_high_water), .stream_raw_stall_cycles(b8_stall_cycles), .stream_entry_done_count(b8_entry_done_count),
        .stream_final_write_count(b8_final_write_count), .stream_p3_reject_count(b8_p3_reject_count), .stream_p3_status(b8_p3_status));

    // Register 0x218: rejected stream lanes plus MMIO writes
    // refused by SPU_Local_Memory, so the host sees a lost scale load.
    reg [31:0] mm_wr_reject_count_r;
    reg [31:0] b8_reject_total_r;
    always @(posedge clk) begin
        if (!resetn || spu_soft_reset) begin
            mm_wr_reject_count_r <= 32'd0;
            b8_reject_total_r    <= 32'd0;
        end else begin
            if (mm_wr_rejected)
                mm_wr_reject_count_r <= mm_wr_reject_count_r + 32'd1;
            b8_reject_total_r <= b8_p3_reject_count + mm_wr_reject_count_r;
        end
    end

    // SPU_Controller only reads SPU_IN (region 0).  The stream does not
    // dequeue while a command is busy, and a command does not start while the
    // stream is active, so the two never use the core port in the same cycle.
    wire core_mem_en = b8_mem0_en || ctrl_mem_en;
    wire core_mem_we = b8_mem0_en && b8_mem0_we;
    wire [1:0] core_mem_region = b8_mem0_en ? b8_mem0_region : 2'd0;
    wire [31:0] core_mem_index = b8_mem0_en ? b8_mem0_local_index : ctrl_mem_index;

    // Capability map (TASK exp1 section 3.2):
    // bit 0     : SPU framework present
    // bits 7:1  : 0 (Q8.8 quantize/SiLU/RMSNorm/RoPE/Softmax/scale-accum/COPY
    //             commands removed)
    // bit 8     : VPU raw-result stream accumulator connected
    // bit 9     : VPU stream uses SPU_PARAM scale table and writes SPU_OUT rows
    // bit 10    : unchanged P2/P3 stream bit
    // bit 11    : P3 dense split-scale support
    // bit 12    : SPU_PARAM split into two banks (P3 double buffer)
    // bit 13    : 0 here; AXI4_Mapping ORs the dual weight port bit
    // bit 14    : FP32 SPU modes 0x10-0x13 and SPU windows present
    // bit 15    : 0
    // bits 31:16: implemented words per SPU memory window
    assign spu_caps = {WORD_DEPTH_16, 1'b0, 1'b1, 1'b0, 5'b11111, 7'b0, 1'b1};

    assign vpu_stream_count = b8_count;
    assign vpu_stream_done_count = b8_done_count;
    assign vpu_stream_drop_count = b8_drop_count;
    assign vpu_stream_out_count = b8_out_count;
    assign vpu_stream_error_count = b8_error_count;
    assign vpu_stream_last_raw = b8_last_raw;
    assign vpu_stream_last_meta = b8_last_meta;
    assign vpu_stream_last_accum_lo = b8_last_accum_lo;
    assign vpu_stream_last_accum_hi = b8_last_accum_hi;
    assign vpu_stream_last_job = b8_last_job;
    assign vpu_stream_last_bank = b8_last_bank;
    assign vpu_stream_fifo_high_water = b8_high_water;
    assign vpu_stream_raw_stall_cycles = b8_stall_cycles;
    assign vpu_stream_entry_done_count = b8_entry_done_count;
    assign vpu_stream_final_write_count = b8_final_write_count;
    assign vpu_stream_p3_reject_count = b8_reject_total_r;
    // bit 0: dequeue FSM idle, bit 1: FIFO empty, bit 2: scale accumulator
    // idle, bit 3: no SPU_OUT write in this cycle, bit 4: all of the above.
    // The host requires bit 4 before it may reuse SPU_PARAM/SPU_OUT.
    assign vpu_stream_status = b8_status;
    assign vpu_stream_p3_status = b8_p3_status;

    // A start is refused with STREAM_BUSY (5) unless the VPU stream is idle
    // (status bit 4) and holds no P3 bank lock.
    wire spu_stream_locked = !(vpu_stream_status[4] && !b8_lock_valid);

    wire          fm_inb_en, fm_outa_en, fm_outa_we, fm_outb_we, fm_rope_en, fm_mask_en;
    wire [11:0]   fm_inb_idx, fm_outa_idx, fm_outb_idx;
    wire [15:0]   fm_outa_be, fm_outb_be;
    wire [127:0]  fm_inb_data, fm_outa_wdata, fm_outa_data, fm_outb_wdata;
    wire [127:0]  fm_rope_data, fm_mask_data;
    wire [6:0]    fm_rope_idx, fm_mask_idx;
    wire [3:0]    fm_gelu_en;
    wire [4*13-1:0]  fm_gelu_idx;
    wire [4*128-1:0] fm_gelu_data;

    SPU_Controller #(
        .AXI_DATA_WIDTH (AXI_DATA_WIDTH)
    ) u_spu_controller (
        .clk          (clk),
        .resetn       (resetn),
        .start        (spu_start),
        .stream_locked(spu_stream_locked),
        .clear_done   (spu_clear_done),
        .soft_reset   (spu_soft_reset),
        .mode         (spu_mode),
        .len          (spu_len),
        .aux0         (spu_aux0),
        .aux1         (spu_aux1),
        .aux2         (spu_aux2),
        .busy         (spu_busy),
        .done         (spu_done),
        .error        (spu_error),
        .error_code   (spu_error_code),
        .mem_en       (ctrl_mem_en),
        .mem_index    (ctrl_mem_index),
        .mem_rdata    (core_mem_rdata),
        .inb_en       (fm_inb_en),
        .inb_idx      (fm_inb_idx),
        .inb_data     (fm_inb_data),
        .outa_en      (fm_outa_en),
        .outa_we      (fm_outa_we),
        .outa_idx     (fm_outa_idx),
        .outa_be      (fm_outa_be),
        .outa_wdata   (fm_outa_wdata),
        .outa_data    (fm_outa_data),
        .outb_we      (fm_outb_we),
        .outb_idx     (fm_outb_idx),
        .outb_be      (fm_outb_be),
        .outb_wdata   (fm_outb_wdata),
        .rope_en      (fm_rope_en),
        .rope_idx     (fm_rope_idx),
        .rope_data    (fm_rope_data),
        .mask_en      (fm_mask_en),
        .mask_idx     (fm_mask_idx),
        .mask_data    (fm_mask_data),
        .gelu_en      (fm_gelu_en),
        .gelu_idx     (fm_gelu_idx),
        .gelu_data    (fm_gelu_data)
    );

    SPU_Memory #(
        .READ_LAT     (3)
    ) u_spu_memory (
        .clk          (clk),
        .resetn       (resetn),
        .ctrl_busy    (spu_busy),
        .wr_en        (mm2_wr_en),
        .wr_region    (mm2_wr_region),
        .wr_index     (mm2_wr_index),
        .wr_data      (mm2_wr_data),
        .wr_strb      (mm2_wr_strb),
        .rd_en        (mm2_rd_en),
        .rd_region    (mm2_rd_region),
        .rd_index     (mm2_rd_index),
        .rd_data      (mm2_rd_data),
        .rd_valid     (mm2_rd_valid),
        .rd_error     (mm2_rd_error),
        .inb_en       (fm_inb_en),
        .inb_idx      (fm_inb_idx),
        .inb_data     (fm_inb_data),
        .outa_en      (fm_outa_en),
        .outa_we      (fm_outa_we),
        .outa_idx     (fm_outa_idx),
        .outa_be      (fm_outa_be),
        .outa_wdata   (fm_outa_wdata),
        .outa_data    (fm_outa_data),
        .outb_we      (fm_outb_we),
        .outb_idx     (fm_outb_idx),
        .outb_be      (fm_outb_be),
        .outb_wdata   (fm_outb_wdata),
        .rope_en      (fm_rope_en),
        .rope_idx     (fm_rope_idx),
        .rope_data    (fm_rope_data),
        .mask_en      (fm_mask_en),
        .mask_idx     (fm_mask_idx),
        .mask_data    (fm_mask_data),
        .gelu_en      (fm_gelu_en),
        .gelu_idx     (fm_gelu_idx),
        .gelu_data    (fm_gelu_data)
    );

    SPU_Local_Memory #(
        .AXI_DATA_WIDTH (AXI_DATA_WIDTH),
        .WORD_DEPTH     (WORD_DEPTH)
    ) u_spu_local_memory (
        .clk            (clk),
        .resetn         (resetn),
        .mm_wr_en       (mm_wr_en),
        .mm_wr_region   (mm_wr_region),
        .mm_wr_index    (mm_wr_index),
        .mm_wr_data     (mm_wr_data),
        .mm_wr_strb     (mm_wr_strb),
        .mm_rd_en       (mm_rd_en),
        .mm_rd_region   (mm_rd_region),
        .mm_rd_index    (mm_rd_index),
        .mm_rd_data     (mm_rd_data),
        .mm_rd_valid    (mm_rd_valid),
        .mm_rd_error    (mm_rd_error),
        .core_en        (core_mem_en),
        .core_we        (core_mem_we),
        .core_region    (core_mem_region),
        .core_index     (core_mem_index),
        .core_wdata     (b8_mem0_wdata),
        .core_wstrb     (b8_mem0_wstrb),
        .core_rdata     (core_mem_rdata),
        .param_core_rdata(bundle8_param_core_rdata),
        .core2_en       (b8_mem1_en),
        .core2_we       (b8_mem1_we),
        .core2_region   (b8_mem1_region),
        .core2_index    (b8_mem1_local_index),
        .core2_wdata    (b8_mem1_wdata),
        .core2_wstrb    (b8_mem1_wstrb),
        .param_mm_rdata (bundle8_param_mm_rdata),
        .core3_scratch_en(b8_mem3_en),
        .core3_scratch_index(b8_mem3_index),
        .core3_scratch_rdata(core_mem3_rdata),
        .stream_p3_bank_lock_valid(b8_lock_valid),
        .stream_p3_bank_lock(b8_lock_bank),
        .mm_wr_rejected (mm_wr_rejected)
    );

endmodule
