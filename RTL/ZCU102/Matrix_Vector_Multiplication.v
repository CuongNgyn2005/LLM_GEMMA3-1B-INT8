/*
 *-----------------------------------------------------------------------------
 * Module      : Matrix_Vector_Multiplication
 * Description : GEMV scheduler, local-memory subsystem, and PMAU controller.
 *
 * Matrix_Vector_Multiplication is the compute core behind AXI4_Mapping.  It
 * owns the local Activation BRAM, banked and optionally sharded Weight BRAM,
 * Result BRAM, active runtime configuration latched from AXI4_Mapping, the
 * compute FSM, the synchronous BRAM read-alignment pipeline, and the PMAU_Full
 * instance.
 *
 * External memory-window behavior:
 * - REGION_ACT writes store activation beats indexed by col_beat.
 * - REGION_WEIGHT writes retain pair-interleaved weight beats.  For every row
 *   pair and beat, the even-row word is followed by the odd-row word; an odd
 *   final row still supplies a zero companion word.  The write-side stride
 *   decoder maps this ABI into eight logical row-slot leaves at 4K depth.
 * - REGION_RESULT reads return raw INT32 result words for CPU/DMA readback.
 *   CPU/DMA writes to REGION_RESULT are not part of the normal compute flow.
 *
 * Compute behavior:
 * - ctrl_start snapshots cfg_rows, cfg_cols/cfg_col_beats, cfg_scale, and
 *   compute_mode, then S_VALIDATE rejects out-of-range or invalid packed-mode
 *   settings before any BRAM read is issued.
 * - S_RUN issues synchronous reads to Activation and Weight BRAM, delays valid
 *   and last metadata through the d/q/x pipeline, and presents aligned beats
 *   to PMAU_Full through valid/ready handshakes.
 * - S_WAIT_RESULT waits for PMAU result_valid after the final beat of a row
 *   and writes the raw INT32 result (or streams it to SPU in P2 x8 mode).
 * - S_DONE holds completion status for host polling, while S_ERROR holds
 *   invalid-configuration status until cleared or restarted.
 *
 * Default packed mode returns raw INT32 sums for each Q8 block so the current
 * host path can apply per-block Q8_0 scales.  The INT8 requantize path has
 * been removed (exp1 5.A): S_VALIDATE rejects compute_mode[1], [2] or [3]
 * through the normal configuration-error status.  The deployed P2 x8
 * raw path is stream-only: raw sums are delivered directly to SPU and do not
 * need a duplicate Result-BRAM retirement before the scheduler advances.
 *-----------------------------------------------------------------------------
 */

`timescale 1ns/1ps

module Matrix_Vector_Multiplication #(
    parameter NUM_LANES          = 16,
    parameter ACT_WIDTH          = 8,
    parameter WEIGHT_WIDTH       = 8,
    parameter ACC_WIDTH          = 32,
    parameter SCALE_WIDTH        = 16,
    parameter SCALE_FRAC_BITS    = 15,
    parameter RESULT_FIFO_DEPTH  = 8,
    parameter AXI_DATA_WIDTH     = 128,
    parameter MAX_ROWS           = 256,
    parameter MAX_COL_BEATS      = 128,
    parameter MAX_GROUP_Q8_BLOCKS = 64
) (
    input  wire                              CLK,
    input  wire                              RST,

    input  wire                              ctrl_start,
    input  wire                              ctrl_clear_done,
    input  wire [15:0]                       cfg_rows,
    input  wire [15:0]                       cfg_cols,
    input  wire [15:0]                       cfg_col_beats,
    input  wire [SCALE_WIDTH-1:0]            cfg_scale,
    // bit 0: one result per Q8 block; bit 4: eight-row mode (needs bit 0);
    // bits 3:1: removed INT8 modes, rejected by S_VALIDATE.
    input  wire [4:0]                        compute_mode,
    input  wire                              cfg_wr_bank,
    input  wire                              cfg_rd_bank,
    input  wire [31:0]                       cfg_job_id,

    output wire                              busy,
    output wire                              done,
    output wire                              error,
    output wire [15:0]                       active_row,
    output wire [15:0]                       active_col_beat,
    output wire                              active_bank,
    output wire                              done_bank,
    output wire [31:0]                       active_job_id,
    output wire [31:0]                       done_job_id,
    output reg                               spu_raw_valid,
    input  wire                              spu_raw_ready,
    output reg  [15:0]                       spu_raw_block,
    output reg  [15:0]                       spu_raw_group_blocks,
    output reg                               spu_raw_last_block,
    output reg                               spu_raw_clear_accum,
    output reg  [31:0]                       spu_raw_job_id,
    output reg                               spu_raw_bank,
    output reg                               spu_raw_done,
    // Eight-row bundle: lane k carries row spu_raw_lane_row[k].  The scale index
    // is the registered result index row*group_blocks + block of that lane.
    output reg  [7:0]                        spu_raw_lane_valid,
    output reg  [8*32-1:0]                   spu_raw_lane_data,
    output reg  [8*16-1:0]                   spu_raw_lane_row,
    output reg  [8*32-1:0]                   spu_raw_lane_scale_index,

    input  wire                              mm_wr_en,
    input  wire [1:0]                        mm_wr_region,
    input  wire [31:0]                       mm_wr_index,
    input  wire [AXI_DATA_WIDTH-1:0]         mm_wr_data,
    input  wire [(AXI_DATA_WIDTH/8)-1:0]     mm_wr_strb,

    // Port 2 (s01_axi) carries only compact ODD row pairs.  The index is the
    // 16-byte word index inside the port 2 WEIGHT window.
    input  wire                              p2_wr_en,
    input  wire [13:0]                       p2_wr_index,
    input  wire [AXI_DATA_WIDTH-1:0]         p2_wr_data,
    input  wire [(AXI_DATA_WIDTH/8)-1:0]     p2_wr_strb,
    // One-cycle pulses for the dual-port weight counters in AXI4_Mapping.
    output reg                               wr_p1_compact_accept,
    output reg                               wr_p2_accept,
    output reg                               wr_p2_bank_reject,
    output reg                               wr_p2_collision,

    input  wire                              mm_rd_en,
    input  wire [1:0]                        mm_rd_region,
    input  wire [31:0]                       mm_rd_index,
    output reg  [AXI_DATA_WIDTH-1:0]         mm_rd_data,
    output reg                               mm_rd_valid,
    output reg                               mm_rd_error
);

    function integer clog2;
        input integer value;
        integer v;
        begin
            v = value - 1;
            for (clog2 = 0; v > 0; clog2 = clog2 + 1)
                v = v >> 1;
        end
    endfunction

    localparam ACT_BEAT_WIDTH       = NUM_LANES * ACT_WIDTH;
    localparam WEIGHT_BEAT_WIDTH    = NUM_LANES * WEIGHT_WIDTH;
    localparam AXI_BYTE_COUNT       = AXI_DATA_WIDTH / 8;
    localparam BANK_COUNT           = 2;
    localparam ACT_BYTE_COUNT       = ACT_BEAT_WIDTH / 8;
    localparam WEIGHT_BANKS         = 2;
    localparam WEIGHT_BANK_WIDTH    = WEIGHT_BEAT_WIDTH / WEIGHT_BANKS;
    localparam WEIGHT_BANK_BYTES    = WEIGHT_BANK_WIDTH / 8;
    localparam RESULT_BYTE_COUNT    = ACC_WIDTH / 8;
    localparam ACT_ADDR_WIDTH       = clog2(MAX_COL_BEATS);
    localparam RESULT_PACK_LANES    = AXI_DATA_WIDTH / ACC_WIDTH;
    localparam RESULT_LANE_SHIFT    = clog2(RESULT_PACK_LANES);
    localparam MAX_RESULT_VALUES    = MAX_ROWS * MAX_GROUP_Q8_BLOCKS;
    localparam RESULT_INDEX_WIDTH   = clog2(MAX_RESULT_VALUES);
    localparam RESULT_WORD_DEPTH    = (MAX_RESULT_VALUES + RESULT_PACK_LANES - 1) / RESULT_PACK_LANES;
    localparam RESULT_ADDR_WIDTH    = clog2(RESULT_WORD_DEPTH);
    localparam WEIGHT_DEPTH         = MAX_ROWS * MAX_COL_BEATS;
    localparam WEIGHT_ADDR_WIDTH    = clog2(WEIGHT_DEPTH);
    // Each 64-bit half of the weight beat has eight SDP UltraRAM row-slot leaves
    // (64 of 72 URAM data bits used).  The external
    // P2 payload remains pair-interleaved, while the write path maps each word
    // into row[2:0] and (row >> 3)*col_beats + beat.  Eight 4K leaves replace
    // the former four 8K row-slot leaves, retaining the same total weight capacity.
    localparam WEIGHT_ROW_SLOT_LEAVES   = 8;
    localparam WEIGHT_LOCAL_ADDR_WIDTH  = clog2(WEIGHT_DEPTH / WEIGHT_ROW_SLOT_LEAVES);
    localparam WEIGHT_RAM_COUNT         = WEIGHT_BANKS * WEIGHT_ROW_SLOT_LEAVES;
    localparam WEIGHT_COMPUTE_ADDR_COUNT = BANK_COUNT * WEIGHT_BANKS;
    localparam WEIGHT_RAM_TOTAL        = BANK_COUNT * WEIGHT_RAM_COUNT;
    localparam LANE_SHIFT           = clog2(NUM_LANES);
    localparam [15:0] NUM_LANES_16          = NUM_LANES;
    localparam [15:0] MAX_ROWS_16           = MAX_ROWS;
    localparam [15:0] MAX_COL_BEATS_16      = MAX_COL_BEATS;
    localparam [15:0] Q8_BLOCK_BEATS_16     = 16'd2;
    // Raw P2 x8 mode may fill the complete PMAU result reservation window
    // before retiring results. PMAU_Full accounts for both FIFO-resident and
    // in-flight row ends, so eight accepted blocks exactly consume (but never
    // exceed) the default eight-entry result FIFO capacity.
    localparam [3:0]  RAW_BURST_MAX          = 4'd8;
    localparam [31:0] RESULT_WORD_DEPTH_32  = RESULT_WORD_DEPTH;

    localparam [1:0] REGION_ACT     = 2'd0;
    localparam [1:0] REGION_WEIGHT  = 2'd1;
    localparam [1:0] REGION_RESULT  = 2'd2;

    localparam [3:0] S_IDLE         = 4'd0;
    localparam [3:0] S_RUN          = 4'd1;
    localparam [3:0] S_WAIT_RESULT  = 4'd2;
    localparam [3:0] S_DONE         = 4'd3;
    localparam [3:0] S_ERROR        = 4'd4;
    localparam [3:0] S_VALIDATE     = 4'd5;
    localparam [3:0] S_DRAIN_RESULT   = 4'd7;
    localparam [3:0] S_RAW_STREAM_HOLD = 4'd11;

    wire [ACT_BEAT_WIDTH-1:0]   act_compute_data;
    wire [ACT_BEAT_WIDTH*BANK_COUNT-1:0] act_compute_data_bank;
    wire [WEIGHT_BEAT_WIDTH-1:0] weight_compute_data;
    wire [WEIGHT_BEAT_WIDTH-1:0] weight_pair_compute_data;
    wire [WEIGHT_BEAT_WIDTH-1:0] weight_quad2_compute_data;
    wire [WEIGHT_BEAT_WIDTH-1:0] weight_quad3_compute_data;
    wire [WEIGHT_BEAT_WIDTH-1:0] weight_quad4_compute_data;
    wire [WEIGHT_BEAT_WIDTH-1:0] weight_quad5_compute_data;
    wire [WEIGHT_BEAT_WIDTH-1:0] weight_quad6_compute_data;
    wire [WEIGHT_BEAT_WIDTH-1:0] weight_quad7_compute_data;
    wire [WEIGHT_BANK_WIDTH*WEIGHT_RAM_TOTAL-1:0] weight_compute_data_leaf;
    reg [ACT_BEAT_WIDTH-1:0]    act_pmau_data;
    reg [WEIGHT_BEAT_WIDTH-1:0] weight_pmau_data;
    reg [WEIGHT_BEAT_WIDTH-1:0] weight_pair_pmau_data;
    reg [WEIGHT_BEAT_WIDTH-1:0] weight_quad2_pmau_data;
    reg [WEIGHT_BEAT_WIDTH-1:0] weight_quad3_pmau_data;
    reg [WEIGHT_BEAT_WIDTH-1:0] weight_quad4_pmau_data;
    reg [WEIGHT_BEAT_WIDTH-1:0] weight_quad5_pmau_data;
    reg [WEIGHT_BEAT_WIDTH-1:0] weight_quad6_pmau_data;
    reg [WEIGHT_BEAT_WIDTH-1:0] weight_quad7_pmau_data;
    wire [AXI_DATA_WIDTH-1:0]   result_cpu_rd_data;
    reg [ACT_ADDR_WIDTH-1:0]    act_compute_addr;
    reg                         compute_rd_en;
    (* keep = "true" *)
    reg [WEIGHT_LOCAL_ADDR_WIDTH-1:0] weight_compute_addr_shared [0:WEIGHT_COMPUTE_ADDR_COUNT-1];
    (* keep = "true" *)
    reg                         weight_compute_en_leaf [0:WEIGHT_RAM_TOTAL-1];
    reg                         mm_rd_pending_r;
    reg [1:0]                   mm_rd_region_d_r;
    reg                         mm_rd_error_d_r;
    reg                         rd_pipe_en_r;
    reg [1:0]                   rd_pipe_region_r;
    reg [31:0]                  rd_pipe_index_r;
    reg                         rd_pipe_bank_r;
    reg                         mm_rd_bank_d_r;

    reg                         wr_pipe_en_r;
    reg [1:0]                   wr_pipe_region_r;
    reg [31:0]                  wr_pipe_index_r;
    reg                         wr_pipe_bank_r;
    reg [15:0]                  wr_pipe_col_beats_r;
    reg                         wr_pipe_compact_r;
    localparam WEIGHT_DIV_STAGES = 14;
    reg [WEIGHT_DIV_STAGES-1:0]  weight_div_valid_r;
    reg [7:0]                    weight_div_rem_r [0:WEIGHT_DIV_STAGES-1];
    reg [13:0]                   weight_div_pair_r [0:WEIGHT_DIV_STAGES-1];
    reg [13:0]                   weight_div_q_r [0:WEIGHT_DIV_STAGES-1];
    // Valid writes have 1..MAX_COL_BEATS (128) beats, so 8 bits are enough.
    reg [7:0]                    weight_div_col_beats_r [0:WEIGHT_DIV_STAGES-1];
    reg                          weight_div_parity_r [0:WEIGHT_DIV_STAGES-1];
    reg                          weight_div_bank_r [0:WEIGHT_DIV_STAGES-1];
    reg                          weight_div_compact_r [0:WEIGHT_DIV_STAGES-1];
    reg                          weight_map_delta_valid_r;
    reg [13:0]                   weight_map_delta_r;
    reg [13:0]                   weight_map_delta_pair_r;
    reg [7:0]                    weight_map_delta_rem_r;
    reg [7:0]                    weight_map_delta_col_beats_r;
    reg                          weight_map_delta_parity_r;
    reg                          weight_map_delta_bank_r;
    reg                          weight_map_delta_compact_r;
    reg                          weight_map_base_valid_r;
    reg [WEIGHT_LOCAL_ADDR_WIDTH-1:0] weight_map_base_r;
    reg [7:0]                    weight_map_base_rem_r;
    reg [1:0]                    weight_map_base_pair_mod4_r;
    reg                          weight_map_base_parity_r;
    reg                          weight_map_base_bank_r;
    reg                          weight_map_base_compact_r;
    reg                         weight_map_valid_r;
    reg [2:0]                   weight_map_row_slot_r;
    reg [WEIGHT_LOCAL_ADDR_WIDTH-1:0] weight_map_local_addr_r;
    reg                         weight_map_bank_r;
    // Data and strobe ride beside the address stages: 14 divider stages,
    // delta, base and map.
    localparam WEIGHT_DATA_DELAY = WEIGHT_DIV_STAGES + 3;
    reg [AXI_DATA_WIDTH-1:0]     weight_data_sr [0:WEIGHT_DATA_DELAY-1];
    reg [(AXI_DATA_WIDTH/8)-1:0] weight_strb_sr [0:WEIGHT_DATA_DELAY-1];
    wire [AXI_DATA_WIDTH-1:0]    weight_map_data = weight_data_sr[WEIGHT_DATA_DELAY-1];
    wire [(AXI_DATA_WIDTH/8)-1:0] weight_map_strb = weight_strb_sr[WEIGHT_DATA_DELAY-1];
    (* keep = "true" *)
    reg [WEIGHT_LOCAL_ADDR_WIDTH-1:0] weight_wr_addr_leaf [0:WEIGHT_RAM_TOTAL-1];
    (* keep = "true" *)
    reg                         weight_wr_en_leaf [0:WEIGHT_RAM_TOTAL-1];
    (* keep = "true" *)
    reg [WEIGHT_BANK_WIDTH-1:0] weight_wr_data_leaf [0:WEIGHT_RAM_TOTAL-1];
    (* keep = "true" *)
    reg [WEIGHT_BANK_BYTES-1:0] weight_wr_strb_leaf [0:WEIGHT_RAM_TOTAL-1];
    reg [BANK_COUNT-1:0]        weight_leaf_stage_valid_r;
    reg [2:0]                   weight_leaf_stage_row_slot_r [0:BANK_COUNT-1];
    (* max_fanout = 8 *)
    reg [WEIGHT_LOCAL_ADDR_WIDTH-1:0] weight_leaf_stage_addr_r [0:BANK_COUNT-1];
    reg [AXI_DATA_WIDTH-1:0]    weight_leaf_stage_data_r [0:BANK_COUNT-1];
    reg [(AXI_DATA_WIDTH/8)-1:0] weight_leaf_stage_strb_r [0:BANK_COUNT-1];
    // Port 2 leaf stage.  Port 2 owns only row slots 2,3,6,7 (odd pair);
    // its write wins over a same-cycle port 1 write to the same leaf.
    reg [BANK_COUNT-1:0]        p2_leaf_stage_valid_r;
    reg [2:0]                   p2_leaf_stage_row_slot_r [0:BANK_COUNT-1];
    (* max_fanout = 8 *)
    reg [WEIGHT_LOCAL_ADDR_WIDTH-1:0] p2_leaf_stage_addr_r [0:BANK_COUNT-1];
    reg [AXI_DATA_WIDTH-1:0]    p2_leaf_stage_data_r [0:BANK_COUNT-1];
    reg [(AXI_DATA_WIDTH/8)-1:0] p2_leaf_stage_strb_r [0:BANK_COUNT-1];
    wire                        p2_map_valid;
    wire [2:0]                  p2_map_row_slot;
    wire [WEIGHT_LOCAL_ADDR_WIDTH-1:0] p2_map_addr;
    wire                        p2_map_bank;
    wire [AXI_DATA_WIDTH-1:0]   p2_map_data;
    wire [(AXI_DATA_WIDTH/8)-1:0] p2_map_strb;
    wire [BANK_COUNT-1:0]       p2_pipe_busy_bank;
    reg [AXI_DATA_WIDTH-1:0]    wr_pipe_data_r;
    reg [(AXI_DATA_WIDTH/8)-1:0] wr_pipe_strb_r;

    reg [3:0]  state_r;
    reg        done_r;
    reg        error_r;
    reg        active_bank_r;
    reg        done_bank_r;
    reg [31:0] active_job_id_r;
    reg [31:0] done_job_id_r;
    reg [15:0] active_rows_r;
    reg [15:0] active_col_beats_r;
    reg [15:0] row_idx_r;
    reg [7:0]  row_lane_valid_r;
    reg [15:0] read_beat_idx_r;
    reg [15:0] block_idx_r;
    reg [15:0] raw_group_issue_limit_r;
    reg [15:0] issue_block_idx_r;
    reg [3:0]  raw_burst_blocks_r;
    reg [3:0]  raw_burst_retired_r;
    reg [15:0] raw_p2_issue_limit_r;
    reg [15:0] group_blocks_r;
    reg [RESULT_INDEX_WIDTH-1:0] result_row_base_r;
    reg [WEIGHT_LOCAL_ADDR_WIDTH-1:0] weight_row_base_r;
    reg group_mode_r;
    // Latched at start: any removed INT8 mode bit (compute_mode[3:1]).
    reg int8_mode_reject_r;

    reg result_write_pending_r;
    (* keep = "true" *)
    reg [RESULT_ADDR_WIDTH-1:0] result_write_addr_bank_r [0:BANK_COUNT-1];
    reg [RESULT_LANE_SHIFT-1:0] result_write_lane_r;
    reg signed [ACC_WIDTH-1:0] result_write_i32_r;
    reg pair_mode_r;
    reg result_writes_done_r;
    reg raw_bundle_accepted_r;

    reg feed_valid_r;
    reg feed_last_r;
    reg read_valid_d_r;
    reg read_last_d_r;
    reg read_req_valid_r;
    reg [ACT_ADDR_WIDTH-1:0] read_req_act_addr_r;
    (* max_fanout = 8 *)
    reg [WEIGHT_LOCAL_ADDR_WIDTH-1:0] read_req_weight_addr_r;
    reg [2:0]                         read_req_row_slot_r;
    reg read_req_last_r;
    reg read_valid_q_r;
    reg read_last_q_r;
    reg read_valid_x_r;
    reg read_last_x_r;
    reg [2:0] read_row_slot_d_r;
    reg [2:0] read_row_slot_q_r;
    reg [2:0] read_row_slot_x_r;

    // Result index row*group_blocks + block.  S_VALIDATE limits rows and
    // blocks, so the index of every valid lane is below MAX_RESULT_VALUES.
    reg [RESULT_INDEX_WIDTH-1:0] raw_group_offset_r [0:7];
    reg [RESULT_INDEX_WIDTH-1:0] raw_row_base_advance_r;
    (* keep = "true" *)
    reg [RESULT_INDEX_WIDTH-1:0] raw_lane_result_index_r [0:7];

    wire [15:0] auto_col_beats =
        (cfg_cols + NUM_LANES_16 - 16'd1) >> LANE_SHIFT;
    wire [15:0] requested_col_beats =
        (cfg_col_beats != 16'd0) ? cfg_col_beats : auto_col_beats;
    wire        requested_group_mode = compute_mode[0];
    wire        requested_int8_mode = compute_mode[1] | compute_mode[2] | compute_mode[3];
    wire        requested_pair_mode = compute_mode[4] && compute_mode[0] && !compute_mode[1];
    wire [15:0] requested_group_blocks =
        requested_group_mode ? (requested_col_beats >> 1) : 16'd1;
    wire active_group_invalid =
        group_mode_r &&
        ((active_col_beats_r[0] != 1'b0) ||
         (group_blocks_r == 16'd0) ||
         (group_blocks_r > MAX_GROUP_Q8_BLOCKS));
    wire active_config_invalid =
        (active_rows_r == 16'd0) ||
        (active_col_beats_r == 16'd0) ||
        (active_rows_r > MAX_ROWS_16) ||
        (active_col_beats_r > MAX_COL_BEATS_16) ||
        active_group_invalid;
    function [7:0] make_row_lane_valid;
        input [15:0] base_row;
        input [15:0] total_rows;
        input        pair_mode;
        begin
            make_row_lane_valid[0] = 1'b1;
            make_row_lane_valid[1] = pair_mode && ((base_row + 16'd1) < total_rows);
            make_row_lane_valid[2] = pair_mode && ((base_row + 16'd2) < total_rows);
            make_row_lane_valid[3] = pair_mode && ((base_row + 16'd3) < total_rows);
            make_row_lane_valid[4] = pair_mode && ((base_row + 16'd4) < total_rows);
            make_row_lane_valid[5] = pair_mode && ((base_row + 16'd5) < total_rows);
            make_row_lane_valid[6] = pair_mode && ((base_row + 16'd6) < total_rows);
            make_row_lane_valid[7] = pair_mode && ((base_row + 16'd7) < total_rows);
        end
    endfunction

    wire pair_lane1_valid = row_lane_valid_r[1];
    wire pair_lane2_valid = row_lane_valid_r[2];
    wire pair_lane3_valid = row_lane_valid_r[3];
    wire pair_lane4_valid = row_lane_valid_r[4];
    wire pair_lane5_valid = row_lane_valid_r[5];
    wire pair_lane6_valid = row_lane_valid_r[6];
    wire pair_lane7_valid = row_lane_valid_r[7];
    // Eight-row mode is only accepted together with group mode.
    wire raw_burst_mode = pair_mode_r;
    wire pair_compute_ownership = pair_mode_r &&
        ((state_r == S_RUN) || (state_r == S_WAIT_RESULT) ||
         (state_r == S_RAW_STREAM_HOLD) || (state_r == S_DRAIN_RESULT)) &&
        (cfg_wr_bank == active_bank_r);
    wire pair_active_input_write_reject =
        mm_wr_en && pair_compute_ownership &&
        ((mm_wr_region == REGION_ACT) || (mm_wr_region == REGION_WEIGHT));
    wire pair_active_write_block = pair_compute_ownership &&
        ((mm_wr_region == REGION_ACT) || (mm_wr_region == REGION_WEIGHT));
    // Port 2 only writes WEIGHT, so the same ownership rule drops it.
    wire p2_active_write_reject = p2_wr_en && pair_compute_ownership;
    wire p2_wr_accept = p2_wr_en && !pair_compute_ownership;
    wire [WEIGHT_DIV_STAGES-1:0] active_bank_weight_div_valid;
    genvar active_bank_div_stage;
    generate
        for (active_bank_div_stage = 0;
             active_bank_div_stage < WEIGHT_DIV_STAGES;
             active_bank_div_stage = active_bank_div_stage + 1) begin : GEN_ACTIVE_BANK_WEIGHT_DIV_VALID
            assign active_bank_weight_div_valid[active_bank_div_stage] =
                weight_div_valid_r[active_bank_div_stage] &&
                (weight_div_bank_r[active_bank_div_stage] == active_bank_r);
        end
    endgenerate

    wire active_bank_weight_write_pipeline_busy =
        (mm_wr_en && (mm_wr_region == REGION_WEIGHT) &&
         (cfg_wr_bank == active_bank_r)) ||
        (wr_pipe_en_r && (wr_pipe_region_r == REGION_WEIGHT) &&
         (wr_pipe_bank_r == active_bank_r)) ||
        (|active_bank_weight_div_valid) ||
        (weight_map_delta_valid_r &&
         (weight_map_delta_bank_r == active_bank_r)) ||
        (weight_map_base_valid_r &&
         (weight_map_base_bank_r == active_bank_r)) ||
        (weight_map_valid_r && (weight_map_bank_r == active_bank_r)) ||
        weight_leaf_stage_valid_r[active_bank_r] ||
        (p2_wr_en && (cfg_wr_bank == active_bank_r)) ||
        p2_pipe_busy_bank[active_bank_r] ||
        p2_leaf_stage_valid_r[active_bank_r];

    wire pmau_activation_ready;
    wire pmau_weight_ready;
    wire pmau_input_ready;
    wire pmau_result_valid;
    wire [ACC_WIDTH-1:0] pmau_result_data;
    wire pmau2_activation_ready;
    wire pmau2_weight_ready;
    wire pmau2_input_ready;
    wire pmau2_result_valid;
    wire [ACC_WIDTH-1:0] pmau2_result_data;
    wire pmau3_activation_ready;
    wire pmau3_weight_ready;
    wire pmau3_input_ready;
    wire pmau3_result_valid;
    wire [ACC_WIDTH-1:0] pmau3_result_data;
    wire pmau4_activation_ready;
    wire pmau4_weight_ready;
    wire pmau4_input_ready;
    wire pmau4_result_valid;
    wire [ACC_WIDTH-1:0] pmau4_result_data;
    wire pmau5_activation_ready, pmau5_weight_ready, pmau5_input_ready, pmau5_result_valid;
    wire [ACC_WIDTH-1:0] pmau5_result_data;
    wire pmau6_activation_ready, pmau6_weight_ready, pmau6_input_ready, pmau6_result_valid;
    wire [ACC_WIDTH-1:0] pmau6_result_data;
    wire pmau7_activation_ready, pmau7_weight_ready, pmau7_input_ready, pmau7_result_valid;
    wire [ACC_WIDTH-1:0] pmau7_result_data;
    wire pmau8_activation_ready, pmau8_weight_ready, pmau8_input_ready, pmau8_result_valid;
    wire [ACC_WIDTH-1:0] pmau8_result_data;
    wire pmau_all_results_valid = pmau_result_valid &&
                                  (!pair_lane1_valid || pmau2_result_valid) &&
                                  (!pair_lane2_valid || pmau3_result_valid) &&
                                  (!pair_lane3_valid || pmau4_result_valid) &&
                                  (!pair_lane4_valid || pmau5_result_valid) &&
                                  (!pair_lane5_valid || pmau6_result_valid) &&
                                  (!pair_lane6_valid || pmau7_result_valid) &&
                                  (!pair_lane7_valid || pmau8_result_valid);
    wire [15:0] next_row_idx = row_idx_r + (pair_mode_r ? 16'd8 : 16'd1);
    wire raw_stream_fire = spu_raw_valid && spu_raw_ready;
    wire raw_burst_more_results =
        (raw_burst_retired_r + 4'd1) < raw_burst_blocks_r;
    // When the current raw bundle is accepted, pop the next already-complete
    // PMAU result directly into the same output register. This preserves the
    // registered ready/valid boundary under backpressure while removing the
    // otherwise idle return through S_WAIT_RESULT between burst results.
    wire raw_burst_chain_request =
        (state_r == S_RAW_STREAM_HOLD) && raw_burst_mode &&
        result_writes_done_r && raw_stream_fire && raw_burst_more_results;
    wire pmau_result_accept =
        ((state_r == S_WAIT_RESULT) || raw_burst_chain_request) &&
        pmau_all_results_valid;
    wire raw_burst_chain_pop = raw_burst_chain_request &&
                               pmau_all_results_valid;
    wire pmau_result_ready = pmau_result_accept;
    wire pmau2_result_ready = pmau_result_accept;
    wire pmau3_result_ready = pmau_result_accept;
    wire pmau4_result_ready = pmau_result_accept;
    wire pmau5_result_ready = pmau_result_accept;
    wire pmau6_result_ready = pmau_result_accept;
    wire pmau7_result_ready = pmau_result_accept;
    wire pmau8_result_ready = pmau_result_accept;
    wire pair_issue_grant = pmau_input_ready &&
                            (!pair_lane1_valid || pmau2_input_ready) &&
                            (!pair_lane2_valid || pmau3_input_ready) &&
                            (!pair_lane3_valid || pmau4_input_ready) &&
                            (!pair_lane4_valid || pmau5_input_ready) &&
                            (!pair_lane5_valid || pmau6_input_ready) &&
                            (!pair_lane6_valid || pmau7_input_ready) &&
                            (!pair_lane7_valid || pmau8_input_ready);
    // One next-burst beat may remain buffered while the current bounded P2
    // result reservation retires.  Keep it out of the PMAUs until S_RUN.
    wire pmau_offer_valid = (state_r == S_RUN) && feed_valid_r &&
                            pair_issue_grant;
    wire pmau_input_fire =
        pmau_offer_valid && pmau_activation_ready && pmau_weight_ready &&
        (!pair_lane1_valid || (pmau2_activation_ready && pmau2_weight_ready)) &&
        (!pair_lane2_valid || (pmau3_activation_ready && pmau3_weight_ready)) &&
        (!pair_lane3_valid || (pmau4_activation_ready && pmau4_weight_ready)) &&
        (!pair_lane4_valid || (pmau5_activation_ready && pmau5_weight_ready)) &&
        (!pair_lane5_valid || (pmau6_activation_ready && pmau6_weight_ready)) &&
        (!pair_lane6_valid || (pmau7_activation_ready && pmau7_weight_ready)) &&
        (!pair_lane7_valid || (pmau8_activation_ready && pmau8_weight_ready));
    wire pmau_result_fire = pmau_result_valid && pmau_result_ready;
    wire wait_after_feed = feed_last_r;
    // In P2 raw x8 mode a block boundary is not necessarily a scheduler
    // boundary. Keep the local-memory stream alive until the bounded eight-block
    // reservation is complete, then clear the read enables once before retire.
    wire p2_block_end_fire = raw_burst_mode && pmau_input_fire && feed_last_r;
    wire p2_burst_continue =
        p2_block_end_fire &&
        ((issue_block_idx_r + 16'd1) < group_blocks_r) &&
        (raw_burst_blocks_r < (RAW_BURST_MAX - 4'd1));
    wire p2_burst_end_fire = p2_block_end_fire && !p2_burst_continue;
    wire legacy_compute_final_clear =
        (!raw_burst_mode) && pmau_input_fire && wait_after_feed;
    wire weight_compute_final_clear =
        legacy_compute_final_clear || p2_burst_end_fire;

    wire p2_read_fast_safe = raw_burst_mode &&
                             (RESULT_FIFO_DEPTH >= RAW_BURST_MAX);
    wire feed_slot_open = !feed_valid_r ||
                          (p2_read_fast_safe && pmau_input_fire);
    wire consume_read_x = read_valid_x_r && feed_slot_open;
    // One enable copy per 128-bit PMAU data group.  The single shared
    // enable drove 1153 flip-flop CE pins and was the worst setup path.
    // keep stops synthesis from merging the copies back into one net.
    (* keep = "true" *) wire pmau_load_act   = (state_r == S_RUN) && read_valid_x_r && feed_slot_open;
    (* keep = "true" *) wire pmau_load_w0    = (state_r == S_RUN) && read_valid_x_r && feed_slot_open;
    (* keep = "true" *) wire pmau_load_w1    = (state_r == S_RUN) && read_valid_x_r && feed_slot_open;
    (* keep = "true" *) wire pmau_load_w2    = (state_r == S_RUN) && read_valid_x_r && feed_slot_open;
    (* keep = "true" *) wire pmau_load_w3    = (state_r == S_RUN) && read_valid_x_r && feed_slot_open;
    (* keep = "true" *) wire pmau_load_w4    = (state_r == S_RUN) && read_valid_x_r && feed_slot_open;
    (* keep = "true" *) wire pmau_load_w5    = (state_r == S_RUN) && read_valid_x_r && feed_slot_open;
    (* keep = "true" *) wire pmau_load_w6    = (state_r == S_RUN) && read_valid_x_r && feed_slot_open;
    (* keep = "true" *) wire pmau_load_w7    = (state_r == S_RUN) && read_valid_x_r && feed_slot_open;
    // Qualified by feed_valid_r, no reset.
    always @(posedge CLK) begin
        if (pmau_load_act) act_pmau_data          <= act_compute_data;
        if (pmau_load_w0)  weight_pmau_data       <= weight_compute_data;
        if (pmau_load_w1)  weight_pair_pmau_data  <= weight_pair_compute_data;
        if (pmau_load_w2)  weight_quad2_pmau_data <= weight_quad2_compute_data;
        if (pmau_load_w3)  weight_quad3_pmau_data <= weight_quad3_compute_data;
        if (pmau_load_w4)  weight_quad4_pmau_data <= weight_quad4_compute_data;
        if (pmau_load_w5)  weight_quad5_pmau_data <= weight_quad5_compute_data;
        if (pmau_load_w6)  weight_quad6_pmau_data <= weight_quad6_compute_data;
        if (pmau_load_w7)  weight_quad7_pmau_data <= weight_quad7_compute_data;
    end
    wire read_x_slot_open = (!read_valid_x_r) || consume_read_x;
    wire shift_q_to_x = read_valid_q_r && read_x_slot_open;
    wire read_q_slot_open = (!read_valid_q_r) || shift_q_to_x;
    wire shift_d_to_q = read_valid_d_r && read_q_slot_open;
    wire read_d_slot_open = (!read_valid_d_r) || shift_d_to_q;
    wire shift_req_to_d = read_req_valid_r && read_d_slot_open;
    wire read_req_slot_open = (!read_req_valid_r) || shift_req_to_d;
    wire read_shift_addr_fire = shift_req_to_d;
    wire [15:0] read_abs_beat = read_beat_idx_r;
    // Tách tín hiệu cho phép phát đọc đến muộn khỏi chuỗi cộng địa chỉ.
    (* keep = "true" *) wire [WEIGHT_LOCAL_ADDR_WIDTH-1:0] issue_weight_local_addr =
        weight_row_base_r + read_abs_beat[WEIGHT_LOCAL_ADDR_WIDTH-1:0];
    wire [2:0] issue_weight_row_slot = row_idx_r[2:0];
    wire [15:0] raw_issue_block_idx =
        raw_burst_mode ? issue_block_idx_r : block_idx_r;
    // raw_group_issue_limit_r always equals {block_idx_r,0} + 2.  It is
    // updated at every block_idx_r assignment so the issue compare starts
    // from a register instead of an adder (former 9-level setup path).
    // In raw_burst_mode issue_read_limit uses raw_p2_issue_limit_r instead.
    wire [15:0] raw_group_issue_limit = raw_group_issue_limit_r;
`ifndef SYNTHESIS
    always @(posedge CLK) begin
        if (RST && (raw_group_issue_limit_r !==
                    ({block_idx_r[14:0], 1'b0} + Q8_BLOCK_BEATS_16)))
            $fatal(1, "[MVM] raw_group_issue_limit_r=%0d block_idx_r=%0d mismatch",
                   raw_group_issue_limit_r, block_idx_r);
    end
`endif
    // Chốt giới hạn P2 khi vào cửa sổ mới; không thêm trạng thái hay chu kỳ.
    // One limit covers the <=RAW_BURST_MAX reservation plus its first lookahead
    // beat; the existing feed register owns that beat across result retirement.
    function [15:0] raw_p2_limit_for_block;
        input [15:0] block_index;
        input [15:0] group_blocks;
        reg [15:0] candidate_end_block;
        reg [15:0] end_block;
        reg [15:0] burst_issue_limit;
        begin
            candidate_end_block = block_index + {12'd0, RAW_BURST_MAX};
            end_block = (candidate_end_block < group_blocks) ?
                        candidate_end_block : group_blocks;
            burst_issue_limit = {end_block[14:0], 1'b0};
            raw_p2_limit_for_block = burst_issue_limit +
                ((end_block < group_blocks) ? 16'd1 : 16'd0);
        end
    endfunction
    wire [15:0] issue_read_limit =
        raw_burst_mode ? raw_p2_issue_limit_r :
        group_mode_r ? raw_group_issue_limit :
                       active_col_beats_r;
    wire p2_can_issue_read =
        (state_r == S_RUN) &&
        read_req_slot_open && read_d_slot_open && read_q_slot_open &&
        read_x_slot_open && feed_slot_open &&
        (read_beat_idx_r < issue_read_limit);
    wire legacy_can_issue_read =
        (state_r == S_RUN) &&
        read_req_slot_open &&
        !read_req_valid_r && !read_valid_d_r && !read_valid_q_r &&
        !read_valid_x_r && !feed_valid_r &&
        (read_beat_idx_r < issue_read_limit);
    wire can_issue_read = p2_read_fast_safe ? p2_can_issue_read :
                                               legacy_can_issue_read;
    wire issue_read_last =
        group_mode_r ? (read_beat_idx_r[0] == 1'b1) :
                       (read_beat_idx_r == (active_col_beats_r - 16'd1));

    // Result BRAM address: four raw INT32 results per word in group mode, one
    // result per word otherwise.
    wire [RESULT_ADDR_WIDTH-1:0] result_wr_addr =
        group_mode_r ? raw_lane_result_index_r[0][RESULT_LANE_SHIFT +: RESULT_ADDR_WIDTH] :
                       row_idx_r[RESULT_ADDR_WIDTH-1:0];
    wire [RESULT_LANE_SHIFT-1:0] result_wr_lane =
        group_mode_r ? raw_lane_result_index_r[0][RESULT_LANE_SHIFT-1:0] :
                       {RESULT_LANE_SHIFT{1'b0}};
    wire result_writeback_fire = result_write_pending_r;

    assign busy            = (state_r == S_RUN) ||
                             (state_r == S_WAIT_RESULT) ||
                             (state_r == S_DRAIN_RESULT) ||
                             (state_r == S_RAW_STREAM_HOLD);
    assign done            = done_r;
    assign error           = error_r;
    assign active_row      = row_idx_r;
    assign active_col_beat = read_abs_beat;
    assign active_bank     = active_bank_r;
    assign done_bank       = done_bank_r;
    assign active_job_id   = active_job_id_r;
    assign done_job_id     = done_job_id_r;

    PMAU_Full #(
        .NUM_LANES         (NUM_LANES),
        .ACT_WIDTH         (ACT_WIDTH),
        .WEIGHT_WIDTH      (WEIGHT_WIDTH),
        .ACC_WIDTH         (ACC_WIDTH),
        .SCALE_WIDTH       (SCALE_WIDTH),
        .SCALE_FRAC_BITS   (SCALE_FRAC_BITS),
        .RESULT_FIFO_DEPTH (RESULT_FIFO_DEPTH)
    ) u_pmau (
        .CLK               (CLK),
        .RST               (RST),
        .compute_mode      ({1'b0, compute_mode[0]}),
        .activation_data   (act_pmau_data),
        .activation_valid  (pmau_offer_valid),
        .activation_ready  (pmau_activation_ready),
        .input_ready       (pmau_input_ready),
        .activation_last   (feed_last_r),
        .weight_data       (weight_pmau_data),
        .scale_factor      (cfg_scale),
        .weight_valid      (pmau_offer_valid),
        .weight_ready      (pmau_weight_ready),
        .weight_last       (feed_last_r),
        .scalar_axpy       (16'd0),
        .result_data       (pmau_result_data),
        .result_valid      (pmau_result_valid),
        .result_ready      (pmau_result_ready),
        .result_last       ()
    );

    PMAU_Full #(
        .NUM_LANES         (NUM_LANES), .ACT_WIDTH (ACT_WIDTH),
        .WEIGHT_WIDTH      (WEIGHT_WIDTH), .ACC_WIDTH (ACC_WIDTH),
        .SCALE_WIDTH       (SCALE_WIDTH), .SCALE_FRAC_BITS (SCALE_FRAC_BITS),
        .RESULT_FIFO_DEPTH (RESULT_FIFO_DEPTH)
    ) u_pmau_pair (
        .CLK               (CLK), .RST (RST), .compute_mode ({1'b0, compute_mode[0]}),
        .activation_data   (act_pmau_data),
        .activation_valid  (pmau_offer_valid && pair_lane1_valid),
        .activation_ready  (pmau2_activation_ready), .input_ready (pmau2_input_ready), .activation_last (feed_last_r),
        .weight_data       (weight_pair_pmau_data), .scale_factor (cfg_scale),
        .weight_valid      (pmau_offer_valid && pair_lane1_valid),
        .weight_ready      (pmau2_weight_ready), .weight_last (feed_last_r),
        .scalar_axpy       (16'd0), .result_data (pmau2_result_data),
        .result_valid      (pmau2_result_valid), .result_ready (pmau2_result_ready),
        .result_last       ()
    );

    PMAU_Full #(
        .NUM_LANES         (NUM_LANES), .ACT_WIDTH (ACT_WIDTH),
        .WEIGHT_WIDTH      (WEIGHT_WIDTH), .ACC_WIDTH (ACC_WIDTH),
        .SCALE_WIDTH       (SCALE_WIDTH), .SCALE_FRAC_BITS (SCALE_FRAC_BITS),
        .RESULT_FIFO_DEPTH (RESULT_FIFO_DEPTH)
    ) u_pmau_quad2 (
        .CLK               (CLK), .RST (RST), .compute_mode ({1'b0, compute_mode[0]}),
        .activation_data   (act_pmau_data),
        .activation_valid  (pmau_offer_valid && pair_lane2_valid),
        .activation_ready  (pmau3_activation_ready), .input_ready (pmau3_input_ready), .activation_last (feed_last_r),
        .weight_data       (weight_quad2_pmau_data), .scale_factor (cfg_scale),
        .weight_valid      (pmau_offer_valid && pair_lane2_valid),
        .weight_ready      (pmau3_weight_ready), .weight_last (feed_last_r),
        .scalar_axpy       (16'd0), .result_data (pmau3_result_data),
        .result_valid      (pmau3_result_valid), .result_ready (pmau3_result_ready),
        .result_last       ()
    );

    PMAU_Full #(
        .NUM_LANES         (NUM_LANES), .ACT_WIDTH (ACT_WIDTH),
        .WEIGHT_WIDTH      (WEIGHT_WIDTH), .ACC_WIDTH (ACC_WIDTH),
        .SCALE_WIDTH       (SCALE_WIDTH), .SCALE_FRAC_BITS (SCALE_FRAC_BITS),
        .RESULT_FIFO_DEPTH (RESULT_FIFO_DEPTH)
    ) u_pmau_quad3 (
        .CLK               (CLK), .RST (RST), .compute_mode ({1'b0, compute_mode[0]}),
        .activation_data   (act_pmau_data),
        .activation_valid  (pmau_offer_valid && pair_lane3_valid),
        .activation_ready  (pmau4_activation_ready), .input_ready (pmau4_input_ready), .activation_last (feed_last_r),
        .weight_data       (weight_quad3_pmau_data), .scale_factor (cfg_scale),
        .weight_valid      (pmau_offer_valid && pair_lane3_valid),
        .weight_ready      (pmau4_weight_ready), .weight_last (feed_last_r),
        .scalar_axpy       (16'd0), .result_data (pmau4_result_data),
        .result_valid      (pmau4_result_valid), .result_ready (pmau4_result_ready),
        .result_last       ()
    );

    PMAU_Full #(.NUM_LANES(NUM_LANES), .ACT_WIDTH(ACT_WIDTH), .WEIGHT_WIDTH(WEIGHT_WIDTH), .ACC_WIDTH(ACC_WIDTH), .SCALE_WIDTH(SCALE_WIDTH), .SCALE_FRAC_BITS(SCALE_FRAC_BITS), .RESULT_FIFO_DEPTH(RESULT_FIFO_DEPTH)) u_pmau_quad4 (
        .CLK(CLK), .RST(RST), .compute_mode({1'b0, compute_mode[0]}), .activation_data(act_pmau_data),
        .activation_valid(pmau_offer_valid && pair_lane4_valid), .activation_ready(pmau5_activation_ready), .input_ready(pmau5_input_ready), .activation_last(feed_last_r),
        .weight_data(weight_quad4_pmau_data), .scale_factor(cfg_scale), .weight_valid(pmau_offer_valid && pair_lane4_valid), .weight_ready(pmau5_weight_ready), .weight_last(feed_last_r),
        .scalar_axpy(16'd0), .result_data(pmau5_result_data), .result_valid(pmau5_result_valid), .result_ready(pmau5_result_ready), .result_last());
    PMAU_Full #(.NUM_LANES(NUM_LANES), .ACT_WIDTH(ACT_WIDTH), .WEIGHT_WIDTH(WEIGHT_WIDTH), .ACC_WIDTH(ACC_WIDTH), .SCALE_WIDTH(SCALE_WIDTH), .SCALE_FRAC_BITS(SCALE_FRAC_BITS), .RESULT_FIFO_DEPTH(RESULT_FIFO_DEPTH)) u_pmau_quad5 (
        .CLK(CLK), .RST(RST), .compute_mode({1'b0, compute_mode[0]}), .activation_data(act_pmau_data),
        .activation_valid(pmau_offer_valid && pair_lane5_valid), .activation_ready(pmau6_activation_ready), .input_ready(pmau6_input_ready), .activation_last(feed_last_r),
        .weight_data(weight_quad5_pmau_data), .scale_factor(cfg_scale), .weight_valid(pmau_offer_valid && pair_lane5_valid), .weight_ready(pmau6_weight_ready), .weight_last(feed_last_r),
        .scalar_axpy(16'd0), .result_data(pmau6_result_data), .result_valid(pmau6_result_valid), .result_ready(pmau6_result_ready), .result_last());
    PMAU_Full #(.NUM_LANES(NUM_LANES), .ACT_WIDTH(ACT_WIDTH), .WEIGHT_WIDTH(WEIGHT_WIDTH), .ACC_WIDTH(ACC_WIDTH), .SCALE_WIDTH(SCALE_WIDTH), .SCALE_FRAC_BITS(SCALE_FRAC_BITS), .RESULT_FIFO_DEPTH(RESULT_FIFO_DEPTH)) u_pmau_quad6 (
        .CLK(CLK), .RST(RST), .compute_mode({1'b0, compute_mode[0]}), .activation_data(act_pmau_data),
        .activation_valid(pmau_offer_valid && pair_lane6_valid), .activation_ready(pmau7_activation_ready), .input_ready(pmau7_input_ready), .activation_last(feed_last_r),
        .weight_data(weight_quad6_pmau_data), .scale_factor(cfg_scale), .weight_valid(pmau_offer_valid && pair_lane6_valid), .weight_ready(pmau7_weight_ready), .weight_last(feed_last_r),
        .scalar_axpy(16'd0), .result_data(pmau7_result_data), .result_valid(pmau7_result_valid), .result_ready(pmau7_result_ready), .result_last());
    PMAU_Full #(.NUM_LANES(NUM_LANES), .ACT_WIDTH(ACT_WIDTH), .WEIGHT_WIDTH(WEIGHT_WIDTH), .ACC_WIDTH(ACC_WIDTH), .SCALE_WIDTH(SCALE_WIDTH), .SCALE_FRAC_BITS(SCALE_FRAC_BITS), .RESULT_FIFO_DEPTH(RESULT_FIFO_DEPTH)) u_pmau_quad7 (
        .CLK(CLK), .RST(RST), .compute_mode({1'b0, compute_mode[0]}), .activation_data(act_pmau_data),
        .activation_valid(pmau_offer_valid && pair_lane7_valid), .activation_ready(pmau8_activation_ready), .input_ready(pmau8_input_ready), .activation_last(feed_last_r),
        .weight_data(weight_quad7_pmau_data), .scale_factor(cfg_scale), .weight_valid(pmau_offer_valid && pair_lane7_valid), .weight_ready(pmau8_weight_ready), .weight_last(feed_last_r),
        .scalar_axpy(16'd0), .result_data(pmau8_result_data), .result_valid(pmau8_result_valid), .result_ready(pmau8_result_ready), .result_last());

    wire [15:0] wr_cfg_col_beats =
        (cfg_col_beats != 16'd0) ? cfg_col_beats : auto_col_beats;

    wire mm_wr_index_compact =
        (mm_wr_region == REGION_WEIGHT) && mm_wr_index[15];

    wire weight_div_input_valid =
        wr_pipe_en_r && (wr_pipe_region_r == REGION_WEIGHT) &&
        (wr_pipe_col_beats_r != 16'd0) &&
        (wr_pipe_col_beats_r <= MAX_COL_BEATS_16);
    wire [7:0] weight_div_s0_trial = {7'd0, wr_pipe_index_r[14]};
    wire weight_div_s0_ge =
        (weight_div_s0_trial >= wr_pipe_col_beats_r[7:0]);

    // Address, data and strobe stages have no reset: only the valid bits do.
    always @(posedge CLK) begin
        if (!RST)
            weight_div_valid_r[0] <= 1'b0;
        else
            weight_div_valid_r[0] <= weight_div_input_valid;
    end
    always @(posedge CLK) begin
        weight_div_rem_r[0] <= weight_div_s0_ge ?
            (weight_div_s0_trial - wr_pipe_col_beats_r[7:0]) :
            weight_div_s0_trial;
        weight_div_pair_r[0] <= weight_div_s0_ge ? 14'h2000 : 14'd0;
        weight_div_q_r[0] <= wr_pipe_index_r[14:1];
        weight_div_col_beats_r[0] <= wr_pipe_col_beats_r[7:0];
        weight_div_parity_r[0] <= wr_pipe_index_r[0];
        weight_div_bank_r[0] <= wr_pipe_bank_r;
        weight_div_compact_r[0] <= wr_pipe_compact_r;
    end

    integer weight_sr_i;
    always @(posedge CLK) begin
        weight_data_sr[0] <= wr_pipe_data_r;
        weight_strb_sr[0] <= wr_pipe_strb_r;
        for (weight_sr_i = 1; weight_sr_i < WEIGHT_DATA_DELAY; weight_sr_i = weight_sr_i + 1) begin
            weight_data_sr[weight_sr_i] <= weight_data_sr[weight_sr_i-1];
            weight_strb_sr[weight_sr_i] <= weight_strb_sr[weight_sr_i-1];
        end
    end

    genvar weight_div_stage_g;
    generate
        for (weight_div_stage_g = 1; weight_div_stage_g < WEIGHT_DIV_STAGES;
             weight_div_stage_g = weight_div_stage_g + 1) begin : GEN_WEIGHT_DIV
            localparam integer DIV_Q_BIT = WEIGHT_DIV_STAGES - 1 - weight_div_stage_g;
            localparam [13:0] DIV_QUOT_BIT = (14'd1 << DIV_Q_BIT);
            wire [7:0] div_trial =
                {weight_div_rem_r[weight_div_stage_g-1][6:0],
                 weight_div_q_r[weight_div_stage_g-1][DIV_Q_BIT]};
            wire div_ge =
                (div_trial >= weight_div_col_beats_r[weight_div_stage_g-1]);

            always @(posedge CLK) begin
                if (!RST)
                    weight_div_valid_r[weight_div_stage_g] <= 1'b0;
                else
                    weight_div_valid_r[weight_div_stage_g] <=
                        weight_div_valid_r[weight_div_stage_g-1];
            end
            always @(posedge CLK) begin
                weight_div_rem_r[weight_div_stage_g] <= div_ge ?
                    (div_trial - weight_div_col_beats_r[weight_div_stage_g-1]) :
                    div_trial;
                weight_div_pair_r[weight_div_stage_g] <= div_ge ?
                    (weight_div_pair_r[weight_div_stage_g-1] | DIV_QUOT_BIT) :
                    weight_div_pair_r[weight_div_stage_g-1];
                weight_div_q_r[weight_div_stage_g] <=
                    weight_div_q_r[weight_div_stage_g-1];
                weight_div_col_beats_r[weight_div_stage_g] <=
                    weight_div_col_beats_r[weight_div_stage_g-1];
                weight_div_parity_r[weight_div_stage_g] <=
                    weight_div_parity_r[weight_div_stage_g-1];
                weight_div_bank_r[weight_div_stage_g] <=
                    weight_div_bank_r[weight_div_stage_g-1];
                weight_div_compact_r[weight_div_stage_g] <=
                    weight_div_compact_r[weight_div_stage_g-1];
            end
        end
    endgenerate

    always @(posedge CLK) begin
        if (!RST) begin
            weight_map_delta_valid_r <= 1'b0;
            weight_map_base_valid_r <= 1'b0;
            weight_map_valid_r <= 1'b0;
        end else begin
            weight_map_delta_valid_r <= weight_div_valid_r[WEIGHT_DIV_STAGES-1];
            weight_map_base_valid_r <= weight_map_delta_valid_r;
            weight_map_valid_r <= weight_map_base_valid_r;
        end
    end
    always @(posedge CLK) begin
        weight_map_delta_r <=
            weight_div_q_r[WEIGHT_DIV_STAGES-1] -
            weight_div_rem_r[WEIGHT_DIV_STAGES-1];
        weight_map_delta_pair_r <= weight_div_pair_r[WEIGHT_DIV_STAGES-1];
        weight_map_delta_rem_r <= weight_div_rem_r[WEIGHT_DIV_STAGES-1];
        weight_map_delta_col_beats_r <=
            weight_div_col_beats_r[WEIGHT_DIV_STAGES-1];
        weight_map_delta_parity_r <= weight_div_parity_r[WEIGHT_DIV_STAGES-1];
        weight_map_delta_bank_r <= weight_div_bank_r[WEIGHT_DIV_STAGES-1];
        weight_map_delta_compact_r <= weight_div_compact_r[WEIGHT_DIV_STAGES-1];

        // Full layout: local = (pair >> 2) * col_beats.
        // Compact even layout (pair = 2q): local = (q >> 1) * col_beats.
        weight_map_base_r <= weight_map_delta_compact_r ?
            ((weight_map_delta_r -
              (weight_map_delta_pair_r[0] ? {6'd0, weight_map_delta_col_beats_r} : 14'd0)) >> 1) :
            ((weight_map_delta_r -
              (weight_map_delta_pair_r[1] ? {5'd0, weight_map_delta_col_beats_r, 1'b0} : 14'd0) -
              (weight_map_delta_pair_r[0] ? {6'd0, weight_map_delta_col_beats_r} : 14'd0)) >> 2);
        weight_map_base_compact_r <= weight_map_delta_compact_r;
        weight_map_base_rem_r <= weight_map_delta_rem_r;
        weight_map_base_pair_mod4_r <= weight_map_delta_pair_r[1:0];
        weight_map_base_parity_r <= weight_map_delta_parity_r;
        weight_map_base_bank_r <= weight_map_delta_bank_r;

        // Compact even: slot = {q[0], 0, parity}.
        weight_map_row_slot_r <= weight_map_base_compact_r ?
            {weight_map_base_pair_mod4_r[0], 1'b0, weight_map_base_parity_r} :
            {weight_map_base_pair_mod4_r, weight_map_base_parity_r};
        weight_map_local_addr_r <= weight_map_base_r + weight_map_base_rem_r;
        weight_map_bank_r <= weight_map_base_bank_r;
    end

    GEMV_Weight_Port2_Map #(
        .AXI_DATA_WIDTH   (AXI_DATA_WIDTH),
        .MAX_COL_BEATS    (MAX_COL_BEATS),
        .LOCAL_ADDR_WIDTH (WEIGHT_LOCAL_ADDR_WIDTH)
    ) u_weight_p2_map (
        .CLK          (CLK),
        .RST          (RST),
        .in_valid     (p2_wr_accept),
        .in_index     (p2_wr_index),
        .in_bank      (cfg_wr_bank),
        .in_col_beats (wr_cfg_col_beats),
        .in_data      (p2_wr_data),
        .in_strb      (p2_wr_strb),
        .out_valid    (p2_map_valid),
        .out_slot     (p2_map_row_slot),
        .out_addr     (p2_map_addr),
        .out_bank     (p2_map_bank),
        .out_data     (p2_map_data),
        .out_strb     (p2_map_strb),
        .busy_bank    (p2_pipe_busy_bank)
    );

    integer col_top_bank_i;
    reg p2_collision_w;
    always @* begin
        p2_collision_w = 1'b0;
        for (col_top_bank_i = 0; col_top_bank_i < BANK_COUNT; col_top_bank_i = col_top_bank_i + 1)
            if (weight_leaf_stage_valid_r[col_top_bank_i] &&
                p2_leaf_stage_valid_r[col_top_bank_i] &&
                (weight_leaf_stage_row_slot_r[col_top_bank_i] ==
                 p2_leaf_stage_row_slot_r[col_top_bank_i]))
                p2_collision_w = 1'b1;
    end

    always @(posedge CLK) begin
        if (!RST) begin
            wr_p1_compact_accept <= 1'b0;
            wr_p2_accept         <= 1'b0;
            wr_p2_bank_reject    <= 1'b0;
            wr_p2_collision      <= 1'b0;
        end else begin
            wr_p1_compact_accept <= mm_wr_en && !pair_active_write_block &&
                                    mm_wr_index_compact;
            wr_p2_accept         <= p2_wr_accept;
            wr_p2_bank_reject    <= p2_active_write_reject;
            wr_p2_collision      <= p2_collision_w;
        end
    end

    integer wr_bank_i;
    integer wr_top_bank_i;
    integer wr_ram_i;
    integer fsm_bank_i;
    integer fsm_ram_i;
    integer fsm_slot_i;
    always @(posedge CLK) begin
        if (!RST) begin
            wr_pipe_en_r <= 1'b0;
            weight_leaf_stage_valid_r <= {BANK_COUNT{1'b0}};
            p2_leaf_stage_valid_r <= {BANK_COUNT{1'b0}};
            for (wr_ram_i = 0; wr_ram_i < WEIGHT_RAM_TOTAL; wr_ram_i = wr_ram_i + 1)
                weight_wr_en_leaf[wr_ram_i] <= 1'b0;
        end else begin
            wr_pipe_en_r <= mm_wr_en && !pair_active_write_block;
            weight_leaf_stage_valid_r <= {BANK_COUNT{1'b0}};
            p2_leaf_stage_valid_r <= {BANK_COUNT{1'b0}};
            if (weight_map_valid_r)
                weight_leaf_stage_valid_r[weight_map_bank_r] <= 1'b1;
            if (p2_map_valid)
                p2_leaf_stage_valid_r[p2_map_bank] <= 1'b1;

            for (wr_ram_i = 0; wr_ram_i < WEIGHT_RAM_TOTAL; wr_ram_i = wr_ram_i + 1)
                weight_wr_en_leaf[wr_ram_i] <= 1'b0;
            for (wr_top_bank_i = 0; wr_top_bank_i < BANK_COUNT; wr_top_bank_i = wr_top_bank_i + 1)
                for (wr_bank_i = 0; wr_bank_i < WEIGHT_BANKS; wr_bank_i = wr_bank_i + 1) begin
                    if (weight_leaf_stage_valid_r[wr_top_bank_i])
                        weight_wr_en_leaf[wr_top_bank_i*WEIGHT_RAM_COUNT +
                                          wr_bank_i*WEIGHT_ROW_SLOT_LEAVES +
                                          weight_leaf_stage_row_slot_r[wr_top_bank_i]] <= 1'b1;
                    if (p2_leaf_stage_valid_r[wr_top_bank_i])
                        weight_wr_en_leaf[wr_top_bank_i*WEIGHT_RAM_COUNT +
                                          wr_bank_i*WEIGHT_ROW_SLOT_LEAVES +
                                          p2_leaf_stage_row_slot_r[wr_top_bank_i]] <= 1'b1;
                end
        end
    end

    // Address, data and strobe of the write stages, no reset.
    integer wd_bank_i;
    integer wd_half_i;
    integer wd_leaf;
    always @(posedge CLK) begin
        if (mm_wr_en) begin
            wr_pipe_region_r <= mm_wr_region;
            // WEIGHT index 32768..49151 is the compact EVEN window
            // (offset 0x180000); feed its half index to the divider.
            wr_pipe_index_r  <= mm_wr_index_compact ?
                                {18'd0, mm_wr_index[13:0]} : mm_wr_index;
            wr_pipe_compact_r <= mm_wr_index_compact;
            wr_pipe_bank_r   <= cfg_wr_bank;
            wr_pipe_col_beats_r <= wr_cfg_col_beats;
            wr_pipe_data_r   <= mm_wr_data;
            wr_pipe_strb_r   <= mm_wr_strb;
        end

        for (wd_bank_i = 0; wd_bank_i < BANK_COUNT; wd_bank_i = wd_bank_i + 1) begin
            // The bank enable keeps one physical register set per bank.
            if (weight_map_valid_r && (weight_map_bank_r == wd_bank_i)) begin
                weight_leaf_stage_row_slot_r[wd_bank_i] <= weight_map_row_slot_r;
                weight_leaf_stage_addr_r[wd_bank_i] <= weight_map_local_addr_r;
                weight_leaf_stage_data_r[wd_bank_i] <= weight_map_data;
                weight_leaf_stage_strb_r[wd_bank_i] <= weight_map_strb;
            end
            if (p2_map_valid && (p2_map_bank == wd_bank_i)) begin
                p2_leaf_stage_row_slot_r[wd_bank_i] <= p2_map_row_slot;
                p2_leaf_stage_addr_r[wd_bank_i] <= p2_map_addr;
                p2_leaf_stage_data_r[wd_bank_i] <= p2_map_data;
                p2_leaf_stage_strb_r[wd_bank_i] <= p2_map_strb;
            end

            for (wd_half_i = 0; wd_half_i < WEIGHT_BANKS; wd_half_i = wd_half_i + 1) begin
                if (weight_leaf_stage_valid_r[wd_bank_i]) begin
                    wd_leaf = wd_bank_i*WEIGHT_RAM_COUNT + wd_half_i*WEIGHT_ROW_SLOT_LEAVES +
                              weight_leaf_stage_row_slot_r[wd_bank_i];
                    weight_wr_addr_leaf[wd_leaf] <= weight_leaf_stage_addr_r[wd_bank_i];
                    weight_wr_data_leaf[wd_leaf] <=
                        weight_leaf_stage_data_r[wd_bank_i][WEIGHT_BANK_WIDTH*wd_half_i +: WEIGHT_BANK_WIDTH];
                    weight_wr_strb_leaf[wd_leaf] <=
                        weight_leaf_stage_strb_r[wd_bank_i][WEIGHT_BANK_BYTES*wd_half_i +: WEIGHT_BANK_BYTES];
                end
                // Port 2 is written after port 1, so it wins on a
                // same-cycle write to the same leaf (counted as collision).
                if (p2_leaf_stage_valid_r[wd_bank_i]) begin
                    wd_leaf = wd_bank_i*WEIGHT_RAM_COUNT + wd_half_i*WEIGHT_ROW_SLOT_LEAVES +
                              p2_leaf_stage_row_slot_r[wd_bank_i];
                    weight_wr_addr_leaf[wd_leaf] <= p2_leaf_stage_addr_r[wd_bank_i];
                    weight_wr_data_leaf[wd_leaf] <=
                        p2_leaf_stage_data_r[wd_bank_i][WEIGHT_BANK_WIDTH*wd_half_i +: WEIGHT_BANK_WIDTH];
                    weight_wr_strb_leaf[wd_leaf] <=
                        p2_leaf_stage_strb_r[wd_bank_i][WEIGHT_BANK_BYTES*wd_half_i +: WEIGHT_BANK_BYTES];
                end
            end
        end
    end

    always @(posedge CLK) begin
        if (!RST) begin
            rd_pipe_en_r     <= 1'b0;
            rd_pipe_region_r <= REGION_RESULT;
            rd_pipe_index_r  <= 32'd0;
            rd_pipe_bank_r   <= 1'b0;
        end else begin
            rd_pipe_en_r <= mm_rd_en;
            if (mm_rd_en) begin
                rd_pipe_region_r <= mm_rd_region;
                rd_pipe_index_r  <= mm_rd_index;
                rd_pipe_bank_r   <= cfg_rd_bank;
            end
        end
    end

    wire mm_rd_accept = rd_pipe_en_r;
    wire act_wr_hit =
        wr_pipe_en_r && (wr_pipe_region_r == REGION_ACT);
    wire result_rd_hit =
        mm_rd_accept && (rd_pipe_region_r == REGION_RESULT) &&
        (rd_pipe_index_r < RESULT_WORD_DEPTH_32);
    wire rd_region_known =
        (rd_pipe_region_r == REGION_ACT) ||
        (rd_pipe_region_r == REGION_WEIGHT) ||
        (rd_pipe_region_r == REGION_RESULT);
    wire rd_index_ok = result_rd_hit;

    wire [ACT_BYTE_COUNT-1:0]    act_wr_strobe =
        wr_pipe_strb_r[ACT_BYTE_COUNT-1:0];
    reg [AXI_DATA_WIDTH-1:0] result_wr_data;
    reg [(AXI_DATA_WIDTH/8)-1:0] result_wr_strobe;
    integer result_lane_i;
    always @* begin
        result_wr_data   = {AXI_DATA_WIDTH{1'b0}};
        result_wr_strobe = {(AXI_DATA_WIDTH/8){1'b0}};
        if (result_writeback_fire) begin
            result_wr_data[ACC_WIDTH*result_write_lane_r +: ACC_WIDTH] =
                result_write_i32_r;
            result_wr_strobe[RESULT_BYTE_COUNT*result_write_lane_r +: RESULT_BYTE_COUNT] =
                {RESULT_BYTE_COUNT{1'b1}};
        end
    end

    wire [ACT_BEAT_WIDTH*BANK_COUNT-1:0] act_cpu_rd_unused_bank;
    wire [WEIGHT_BANK_WIDTH*WEIGHT_RAM_TOTAL-1:0] weight_cpu_rd_unused;
    wire [AXI_DATA_WIDTH*BANK_COUNT-1:0] result_cpu_rd_data_bank;
    wire [AXI_DATA_WIDTH*BANK_COUNT-1:0] result_compute_rd_unused_bank;

    assign act_compute_data =
        act_compute_data_bank[ACT_BEAT_WIDTH*active_bank_r +: ACT_BEAT_WIDTH];

    genvar act_bank_g;
    generate
        for (act_bank_g = 0; act_bank_g < BANK_COUNT; act_bank_g = act_bank_g + 1) begin : GEN_ACT_BANK
            Dual_Port_BRAM #(
                .AWIDTH (ACT_ADDR_WIDTH),
                .DWIDTH (ACT_BEAT_WIDTH),
                .OUTPUT_REG (1),
                .USE_URAM (0)
            ) u_act_bram (
                .clka  (CLK),
                .ena   (act_wr_hit && (wr_pipe_bank_r == act_bank_g)),
                .wea   (act_wr_strobe),
                .addra (wr_pipe_index_r[ACT_ADDR_WIDTH-1:0]),
                .dina  (wr_pipe_data_r[ACT_BEAT_WIDTH-1:0]),
                .douta (act_cpu_rd_unused_bank[ACT_BEAT_WIDTH*act_bank_g +: ACT_BEAT_WIDTH]),
                .clkb  (CLK),
                .enb   (compute_rd_en && (active_bank_r == act_bank_g)),
                .web   ({ACT_BYTE_COUNT{1'b0}}),
                .addrb (act_compute_addr),
                .dinb  ({ACT_BEAT_WIDTH{1'b0}}),
                .doutb (act_compute_data_bank[ACT_BEAT_WIDTH*act_bank_g +: ACT_BEAT_WIDTH])
            );
        end
    endgenerate

    genvar weight_top_bank_g;
    genvar weight_bank_g;
    genvar weight_row_slot_g;
    generate
        for (weight_top_bank_g = 0; weight_top_bank_g < BANK_COUNT;
             weight_top_bank_g = weight_top_bank_g + 1) begin : GEN_WEIGHT_TOP_BANK
            for (weight_bank_g = 0; weight_bank_g < WEIGHT_BANKS;
                 weight_bank_g = weight_bank_g + 1) begin : GEN_WEIGHT_BANK
                 for (weight_row_slot_g = 0; weight_row_slot_g < WEIGHT_ROW_SLOT_LEAVES;
                      weight_row_slot_g = weight_row_slot_g + 1) begin : GEN_WEIGHT_ROW_SLOT
                     localparam integer WEIGHT_RAM_INDEX =
                         weight_top_bank_g * WEIGHT_RAM_COUNT +
                         weight_bank_g * WEIGHT_ROW_SLOT_LEAVES + weight_row_slot_g;
                     localparam integer WEIGHT_COMPUTE_ADDR_INDEX =
                         weight_top_bank_g * WEIGHT_BANKS + weight_bank_g;
                    Dual_Port_BRAM #(
                        .AWIDTH (WEIGHT_LOCAL_ADDR_WIDTH),
                        .DWIDTH (WEIGHT_BANK_WIDTH),
                        .OUTPUT_REG (1),
                        .USE_URAM (1)
                    ) u_weight_bram_bank (
                        .clka  (CLK),
                        .ena   (weight_wr_en_leaf[WEIGHT_RAM_INDEX]),
                        .wea   (weight_wr_strb_leaf[WEIGHT_RAM_INDEX]),
                        .addra (weight_wr_addr_leaf[WEIGHT_RAM_INDEX]),
                        .dina  (weight_wr_data_leaf[WEIGHT_RAM_INDEX]),
                        .douta (),
                        .clkb  (CLK),
                        .enb   (weight_compute_en_leaf[WEIGHT_RAM_INDEX]),
                        .web   ({WEIGHT_BANK_BYTES{1'b0}}),
                        .addrb (weight_compute_addr_shared[WEIGHT_COMPUTE_ADDR_INDEX]),
                        .dinb  ({WEIGHT_BANK_WIDTH{1'b0}}),
                        .doutb (weight_compute_data_leaf[WEIGHT_BANK_WIDTH*WEIGHT_RAM_INDEX +: WEIGHT_BANK_WIDTH])
                    );
                end
            end
        end
    endgenerate

    // Eight-row mode starts every row group at a multiple of eight, so lane k
    // always reads row slot k.  Only lane 0 also serves the one-row modes and
    // needs the row-slot mux.
    genvar mux_half_g;
    generate
        for (mux_half_g = 0; mux_half_g < WEIGHT_BANKS; mux_half_g = mux_half_g + 1) begin : GEN_WEIGHT_READ_MUX
            assign weight_compute_data[WEIGHT_BANK_WIDTH*mux_half_g +: WEIGHT_BANK_WIDTH] = active_bank_r ?
                weight_compute_data_leaf[WEIGHT_BANK_WIDTH*(WEIGHT_RAM_COUNT + mux_half_g*WEIGHT_ROW_SLOT_LEAVES + read_row_slot_x_r) +: WEIGHT_BANK_WIDTH] :
                weight_compute_data_leaf[WEIGHT_BANK_WIDTH*(mux_half_g*WEIGHT_ROW_SLOT_LEAVES + read_row_slot_x_r) +: WEIGHT_BANK_WIDTH];
            assign weight_pair_compute_data[WEIGHT_BANK_WIDTH*mux_half_g +: WEIGHT_BANK_WIDTH] = active_bank_r ?
                weight_compute_data_leaf[WEIGHT_BANK_WIDTH*(WEIGHT_RAM_COUNT + mux_half_g*WEIGHT_ROW_SLOT_LEAVES + 1) +: WEIGHT_BANK_WIDTH] :
                weight_compute_data_leaf[WEIGHT_BANK_WIDTH*(mux_half_g*WEIGHT_ROW_SLOT_LEAVES + 1) +: WEIGHT_BANK_WIDTH];
            assign weight_quad2_compute_data[WEIGHT_BANK_WIDTH*mux_half_g +: WEIGHT_BANK_WIDTH] = active_bank_r ?
                weight_compute_data_leaf[WEIGHT_BANK_WIDTH*(WEIGHT_RAM_COUNT + mux_half_g*WEIGHT_ROW_SLOT_LEAVES + 2) +: WEIGHT_BANK_WIDTH] :
                weight_compute_data_leaf[WEIGHT_BANK_WIDTH*(mux_half_g*WEIGHT_ROW_SLOT_LEAVES + 2) +: WEIGHT_BANK_WIDTH];
            assign weight_quad3_compute_data[WEIGHT_BANK_WIDTH*mux_half_g +: WEIGHT_BANK_WIDTH] = active_bank_r ?
                weight_compute_data_leaf[WEIGHT_BANK_WIDTH*(WEIGHT_RAM_COUNT + mux_half_g*WEIGHT_ROW_SLOT_LEAVES + 3) +: WEIGHT_BANK_WIDTH] :
                weight_compute_data_leaf[WEIGHT_BANK_WIDTH*(mux_half_g*WEIGHT_ROW_SLOT_LEAVES + 3) +: WEIGHT_BANK_WIDTH];
            assign weight_quad4_compute_data[WEIGHT_BANK_WIDTH*mux_half_g +: WEIGHT_BANK_WIDTH] = active_bank_r ?
                weight_compute_data_leaf[WEIGHT_BANK_WIDTH*(WEIGHT_RAM_COUNT + mux_half_g*WEIGHT_ROW_SLOT_LEAVES + 4) +: WEIGHT_BANK_WIDTH] :
                weight_compute_data_leaf[WEIGHT_BANK_WIDTH*(mux_half_g*WEIGHT_ROW_SLOT_LEAVES + 4) +: WEIGHT_BANK_WIDTH];
            assign weight_quad5_compute_data[WEIGHT_BANK_WIDTH*mux_half_g +: WEIGHT_BANK_WIDTH] = active_bank_r ?
                weight_compute_data_leaf[WEIGHT_BANK_WIDTH*(WEIGHT_RAM_COUNT + mux_half_g*WEIGHT_ROW_SLOT_LEAVES + 5) +: WEIGHT_BANK_WIDTH] :
                weight_compute_data_leaf[WEIGHT_BANK_WIDTH*(mux_half_g*WEIGHT_ROW_SLOT_LEAVES + 5) +: WEIGHT_BANK_WIDTH];
            assign weight_quad6_compute_data[WEIGHT_BANK_WIDTH*mux_half_g +: WEIGHT_BANK_WIDTH] = active_bank_r ?
                weight_compute_data_leaf[WEIGHT_BANK_WIDTH*(WEIGHT_RAM_COUNT + mux_half_g*WEIGHT_ROW_SLOT_LEAVES + 6) +: WEIGHT_BANK_WIDTH] :
                weight_compute_data_leaf[WEIGHT_BANK_WIDTH*(mux_half_g*WEIGHT_ROW_SLOT_LEAVES + 6) +: WEIGHT_BANK_WIDTH];
            assign weight_quad7_compute_data[WEIGHT_BANK_WIDTH*mux_half_g +: WEIGHT_BANK_WIDTH] = active_bank_r ?
                weight_compute_data_leaf[WEIGHT_BANK_WIDTH*(WEIGHT_RAM_COUNT + mux_half_g*WEIGHT_ROW_SLOT_LEAVES + 7) +: WEIGHT_BANK_WIDTH] :
                weight_compute_data_leaf[WEIGHT_BANK_WIDTH*(mux_half_g*WEIGHT_ROW_SLOT_LEAVES + 7) +: WEIGHT_BANK_WIDTH];
        end
    endgenerate

    assign result_cpu_rd_data =
        result_cpu_rd_data_bank[AXI_DATA_WIDTH*mm_rd_bank_d_r +: AXI_DATA_WIDTH];

    genvar result_bank_g;
    generate
        for (result_bank_g = 0; result_bank_g < BANK_COUNT; result_bank_g = result_bank_g + 1) begin : GEN_RESULT_BANK
            Dual_Port_BRAM #(
                .AWIDTH (RESULT_ADDR_WIDTH),
                .DWIDTH (AXI_DATA_WIDTH),
                .USE_URAM (0)
            ) u_result_bram (
                .clka  (CLK),
                .ena   (result_rd_hit && (rd_pipe_bank_r == result_bank_g)),
                .wea   ({(AXI_DATA_WIDTH/8){1'b0}}),
                .addra (rd_pipe_index_r[RESULT_ADDR_WIDTH-1:0]),
                .dina  ({AXI_DATA_WIDTH{1'b0}}),
                .douta (result_cpu_rd_data_bank[AXI_DATA_WIDTH*result_bank_g +: AXI_DATA_WIDTH]),
                .clkb  (CLK),
                .enb   (result_writeback_fire && (active_bank_r == result_bank_g)),
                .web   (result_wr_strobe),
                .addrb (result_write_addr_bank_r[result_bank_g]),
                .dinb  (result_wr_data),
                .doutb (result_compute_rd_unused_bank[AXI_DATA_WIDTH*result_bank_g +: AXI_DATA_WIDTH])
            );
        end
    endgenerate

    always @(posedge CLK) begin
        if (!RST) begin
            mm_rd_data  <= {AXI_DATA_WIDTH{1'b0}};
            mm_rd_valid <= 1'b0;
            mm_rd_error <= 1'b0;
            mm_rd_pending_r  <= 1'b0;
            mm_rd_region_d_r <= REGION_ACT;
            mm_rd_error_d_r  <= 1'b0;
            mm_rd_bank_d_r   <= 1'b0;
        end else begin
            mm_rd_pending_r <= mm_rd_accept;
            if (mm_rd_accept) begin
                mm_rd_region_d_r <= rd_pipe_region_r;
                mm_rd_error_d_r  <= (!rd_region_known) || (!rd_index_ok);
                mm_rd_bank_d_r   <= rd_pipe_bank_r;
            end

            mm_rd_valid <= mm_rd_pending_r;
            mm_rd_error <= 1'b0;
            mm_rd_data  <= {AXI_DATA_WIDTH{1'b0}};

            if (mm_rd_pending_r) begin
                mm_rd_error <= mm_rd_error_d_r;
                case (mm_rd_region_d_r)
                    REGION_ACT: begin
                        mm_rd_error <= 1'b1;
                    end

                    REGION_WEIGHT: begin
                        mm_rd_error <= 1'b1;
                    end

                    REGION_RESULT: begin
                        mm_rd_data <= result_cpu_rd_data;
                    end

                    default: begin
                        mm_rd_error <= 1'b1;
                    end
                endcase
            end
        end
    end

    // Result and stream payload, no reset.  spu_raw_valid or
    // result_write_pending_r qualifies it, and both are 0 whenever it loads
    // without a result, so the enable does not wait for the eight PMAUs.
    // A load in S_RAW_STREAM_HOLD fetches the next block of the burst.
    wire raw_payload_next = (state_r == S_RAW_STREAM_HOLD);
    wire raw_payload_load = (state_r == S_WAIT_RESULT) || raw_burst_chain_request;
    wire [15:0] raw_payload_block = block_idx_r + {15'd0, raw_payload_next};
    integer payload_i;
    always @(posedge CLK) begin
        if (raw_payload_load) begin
            for (payload_i = 0; payload_i < BANK_COUNT; payload_i = payload_i + 1)
                result_write_addr_bank_r[payload_i] <= result_wr_addr;
            result_write_lane_r <= result_wr_lane;
            result_write_i32_r <= pmau_result_data;

            spu_raw_block <= raw_payload_block;
            spu_raw_group_blocks <= group_blocks_r;
            spu_raw_last_block <= ((raw_payload_block + 16'd1) >= group_blocks_r);
            spu_raw_clear_accum <= (raw_payload_block == 16'd0);
            spu_raw_job_id <= active_job_id_r;
            spu_raw_bank <= active_bank_r;
            spu_raw_lane_data <= {pmau8_result_data,pmau7_result_data,pmau6_result_data,pmau5_result_data,
                                  pmau4_result_data,pmau3_result_data,pmau2_result_data,pmau_result_data};
            for (payload_i = 0; payload_i < 8; payload_i = payload_i + 1) begin
                spu_raw_lane_row[16*payload_i +: 16] <= row_idx_r + payload_i;
                spu_raw_lane_scale_index[32*payload_i +: 32] <=
                    raw_lane_result_index_r[payload_i] + raw_payload_next;
            end
        end
    end

    always @(posedge CLK) begin
        if (!RST) begin
            state_r             <= S_IDLE;
            done_r              <= 1'b0;
            error_r             <= 1'b0;
            active_bank_r        <= 1'b0;
            done_bank_r          <= 1'b0;
            active_job_id_r      <= 32'd0;
            done_job_id_r        <= 32'd0;
            active_rows_r       <= 16'd0;
            active_col_beats_r  <= 16'd0;
            row_idx_r           <= 16'd0;
            row_lane_valid_r    <= 8'b00000001;
            read_beat_idx_r     <= 16'd0;
            block_idx_r          <= 16'd0;
            raw_group_issue_limit_r <= Q8_BLOCK_BEATS_16;
            issue_block_idx_r    <= 16'd0;
            raw_burst_blocks_r   <= 4'd0;
            raw_burst_retired_r  <= 4'd0;
            raw_p2_issue_limit_r <= 16'd0;
            group_blocks_r       <= 16'd1;
            result_row_base_r    <= {RESULT_INDEX_WIDTH{1'b0}};
            weight_row_base_r   <= {WEIGHT_LOCAL_ADDR_WIDTH{1'b0}};
            group_mode_r         <= 1'b0;
            int8_mode_reject_r   <= 1'b0;
            result_write_pending_r <= 1'b0;
            pair_mode_r <= 1'b0;
            result_writes_done_r <= 1'b0;
            raw_bundle_accepted_r <= 1'b0;
            spu_raw_valid       <= 1'b0;
            spu_raw_done        <= 1'b0;
            spu_raw_lane_valid <= 8'd0;
            feed_valid_r        <= 1'b0;
            feed_last_r         <= 1'b0;
            read_req_valid_r    <= 1'b0;
            read_req_act_addr_r <= {ACT_ADDR_WIDTH{1'b0}};
            read_req_weight_addr_r <= {WEIGHT_LOCAL_ADDR_WIDTH{1'b0}};
            read_req_row_slot_r <= 3'd0;
            read_req_last_r     <= 1'b0;
            read_valid_d_r      <= 1'b0;
            read_last_d_r       <= 1'b0;
            read_valid_q_r      <= 1'b0;
            read_last_q_r       <= 1'b0;
            read_valid_x_r      <= 1'b0;
            read_last_x_r       <= 1'b0;
            read_row_slot_d_r   <= 3'd0;
            read_row_slot_q_r   <= 3'd0;
            read_row_slot_x_r   <= 3'd0;
            compute_rd_en       <= 1'b0;
            act_compute_addr    <= {ACT_ADDR_WIDTH{1'b0}};
            for (fsm_bank_i = 0; fsm_bank_i < WEIGHT_COMPUTE_ADDR_COUNT; fsm_bank_i = fsm_bank_i + 1)
                weight_compute_addr_shared[fsm_bank_i] <= {WEIGHT_LOCAL_ADDR_WIDTH{1'b0}};
            for (fsm_bank_i = 0; fsm_bank_i < 8; fsm_bank_i = fsm_bank_i + 1) begin
                raw_group_offset_r[fsm_bank_i] <= {RESULT_INDEX_WIDTH{1'b0}};
                raw_lane_result_index_r[fsm_bank_i] <= {RESULT_INDEX_WIDTH{1'b0}};
            end
            raw_row_base_advance_r <= {RESULT_INDEX_WIDTH{1'b0}};
            for (fsm_ram_i = 0; fsm_ram_i < WEIGHT_RAM_TOTAL; fsm_ram_i = fsm_ram_i + 1) begin
                weight_compute_en_leaf[fsm_ram_i]   <= 1'b0;
            end
        end else begin
            compute_rd_en  <= 1'b0;
            result_write_pending_r <= 1'b0;
            spu_raw_done  <= 1'b0;
            for (fsm_ram_i = 0; fsm_ram_i < WEIGHT_RAM_TOTAL; fsm_ram_i = fsm_ram_i + 1) begin
                weight_compute_en_leaf[fsm_ram_i] <= 1'b0;
            end
            if (shift_req_to_d)
                read_req_valid_r <= 1'b0;
            if (shift_d_to_q)
                read_valid_d_r <= 1'b0;

            if (read_shift_addr_fire) begin
                for (fsm_bank_i = 0; fsm_bank_i < WEIGHT_BANKS; fsm_bank_i = fsm_bank_i + 1) begin
                    weight_compute_addr_shared[active_bank_r*WEIGHT_BANKS + fsm_bank_i]
                        <= read_req_weight_addr_r;
                end
                for (fsm_bank_i = 0; fsm_bank_i < WEIGHT_BANKS; fsm_bank_i = fsm_bank_i + 1)
                    for (fsm_slot_i = 0; fsm_slot_i < WEIGHT_ROW_SLOT_LEAVES; fsm_slot_i = fsm_slot_i + 1)
                        weight_compute_en_leaf[active_bank_r*WEIGHT_RAM_COUNT +
                                               fsm_bank_i*WEIGHT_ROW_SLOT_LEAVES + fsm_slot_i]
                            <= (read_req_row_slot_r == fsm_slot_i) ||
                               ((fsm_slot_i != 0) && row_lane_valid_r[fsm_slot_i]);
            end

            if (weight_compute_final_clear) begin
                for (fsm_ram_i = 0; fsm_ram_i < WEIGHT_RAM_TOTAL; fsm_ram_i = fsm_ram_i + 1)
                    weight_compute_en_leaf[fsm_ram_i] <= 1'b0;
            end

            if (ctrl_clear_done) begin
                done_r  <= 1'b0;
                error_r <= 1'b0;
            end
            if (pair_active_input_write_reject || p2_active_write_reject)
                error_r <= 1'b1;

            case (state_r)
                S_IDLE: begin
                    feed_valid_r       <= 1'b0;
                    feed_last_r        <= 1'b0;
                    read_valid_d_r     <= 1'b0;
                    read_req_valid_r   <= 1'b0;
                    read_valid_q_r     <= 1'b0;
                    read_valid_x_r     <= 1'b0;
                    read_beat_idx_r    <= 16'd0;
                    row_idx_r          <= 16'd0;
                    block_idx_r        <= 16'd0;
                    raw_group_issue_limit_r <= Q8_BLOCK_BEATS_16;
                    issue_block_idx_r  <= 16'd0;
                    raw_burst_blocks_r <= 4'd0;
                    raw_burst_retired_r <= 4'd0;
                    result_row_base_r  <= {RESULT_INDEX_WIDTH{1'b0}};
                    weight_row_base_r  <= {WEIGHT_LOCAL_ADDR_WIDTH{1'b0}};

                    if (ctrl_start) begin
                        done_r <= 1'b0;
                        error_r            <= 1'b0;
                        active_rows_r      <= cfg_rows;
                        active_col_beats_r <= requested_col_beats;
                        group_mode_r       <= requested_group_mode;
                        int8_mode_reject_r <= requested_int8_mode;
                        pair_mode_r        <= requested_pair_mode;
                        group_blocks_r     <= requested_group_blocks;
                        active_bank_r      <= cfg_wr_bank;
                        active_job_id_r    <= cfg_job_id;
                        state_r            <= S_VALIDATE;
                    end
                end

                S_VALIDATE: begin
                    feed_valid_r <= 1'b0;
                    if (active_config_invalid || int8_mode_reject_r) begin
                        error_r <= 1'b1;
                        done_r  <= 1'b1;
                        done_bank_r <= active_bank_r;
                        done_job_id_r <= active_job_id_r;
                        state_r <= S_ERROR;
                    end else if (!active_bank_weight_write_pipeline_busy) begin
                        row_lane_valid_r <= make_row_lane_valid(
                            16'd0, active_rows_r, pair_mode_r);
                        for (fsm_bank_i = 0; fsm_bank_i < 8; fsm_bank_i = fsm_bank_i + 1) begin
                            raw_group_offset_r[fsm_bank_i] <= group_blocks_r * fsm_bank_i;
                            raw_lane_result_index_r[fsm_bank_i] <= group_blocks_r * fsm_bank_i;
                        end
                        raw_row_base_advance_r <= pair_mode_r ? (group_blocks_r << 3) :
                                                                group_blocks_r;
                        raw_p2_issue_limit_r <= raw_p2_limit_for_block(16'd0, group_blocks_r);
                        state_r <= S_RUN;
                    end
                end

                S_RUN: begin
                    if (pmau_input_fire)
                        feed_valid_r <= 1'b0;

                    if (consume_read_x) begin
                        feed_valid_r <= 1'b1;
                        feed_last_r  <= read_last_x_r;
                        read_valid_x_r <= 1'b0;
                    end

                    if (shift_q_to_x) begin
                        read_valid_x_r <= 1'b1;
                        read_last_x_r  <= read_last_q_r;
                        read_row_slot_x_r <= read_row_slot_q_r;
                        read_valid_q_r <= 1'b0;
                    end

                    if (shift_d_to_q) begin
                        read_valid_q_r <= 1'b1;
                        read_last_q_r  <= read_last_d_r;
                        read_row_slot_q_r <= read_row_slot_d_r;
                    end

                    if (shift_req_to_d) begin
                        compute_rd_en       <= 1'b1;
                        act_compute_addr    <= read_req_act_addr_r;
                        read_valid_d_r      <= 1'b1;
                        read_last_d_r       <= read_req_last_r;
                        read_row_slot_d_r   <= read_req_row_slot_r;
                    end

                    if (can_issue_read) begin
                        read_req_valid_r      <= 1'b1;
                        read_req_act_addr_r   <= read_abs_beat[ACT_ADDR_WIDTH-1:0];
                        read_req_weight_addr_r <= issue_weight_local_addr;
                        read_req_row_slot_r    <= issue_weight_row_slot;
                        read_req_last_r       <= issue_read_last;
                        read_beat_idx_r       <= read_beat_idx_r + 16'd1;
                    end

                    if (pmau_input_fire && wait_after_feed) begin
                        if (raw_burst_mode) begin
                            if (p2_burst_continue) begin
                                // Preserve req/d/q/x/feed at intermediate Q8
                                // boundaries so the next block arrives without
                                // a local-memory refill bubble.
                                issue_block_idx_r  <= issue_block_idx_r + 16'd1;
                                raw_burst_blocks_r <= raw_burst_blocks_r + 4'd1;
                                state_r            <= S_RUN;
                            end else begin
                                // The eighth (or final short-burst) block is the
                                // only P2 boundary that flushes before retire.
                                // A simultaneously consumed read_x beat is the
                                // first beat of the next reservation.  Preserve
                                // it while clearing every upstream read stage.
                                compute_rd_en    <= 1'b0;
                                read_req_valid_r <= 1'b0;
                                read_valid_d_r   <= 1'b0;
                                read_valid_q_r   <= 1'b0;
                                read_valid_x_r   <= 1'b0;
                                raw_burst_blocks_r  <= raw_burst_blocks_r + 4'd1;
                                raw_burst_retired_r <= 4'd0;
                                state_r             <= S_WAIT_RESULT;
                            end
                        end else begin
                            feed_valid_r     <= 1'b0;
                            compute_rd_en    <= 1'b0;
                            read_req_valid_r <= 1'b0;
                            read_valid_d_r   <= 1'b0;
                            read_valid_q_r   <= 1'b0;
                            read_valid_x_r   <= 1'b0;
                            state_r           <= S_WAIT_RESULT;
                        end
                    end
                end

                S_WAIT_RESULT: begin
                    if (!raw_burst_mode)
                        feed_valid_r <= 1'b0;
                    if (pmau_result_fire) begin
                        if (raw_burst_mode) begin
                            result_writes_done_r <= 1'b1;
                            spu_raw_valid        <= 1'b1;
                        end else begin
                            // Write the Result BRAM first, then stream.
                            result_write_pending_r <= 1'b1;
                            result_writes_done_r   <= 1'b0;
                        end
                        raw_bundle_accepted_r <= 1'b0;
                        spu_raw_lane_valid <= row_lane_valid_r;
                        state_r <= S_RAW_STREAM_HOLD;
                    end
                end

                S_RAW_STREAM_HOLD: begin
                    if (!raw_burst_mode)
                        feed_valid_r <= 1'b0;
                    if (raw_burst_chain_pop) begin
                        // The current stream bundle and the next PMAU result
                        // retire on the same edge. Replace the output payload
                        // with block N+1 and keep valid asserted continuously.
                        raw_burst_retired_r <= raw_burst_retired_r + 4'd1;
                        block_idx_r <= block_idx_r + 16'd1;
                        raw_group_issue_limit_r <= raw_group_issue_limit_r + 16'd2;
                        for (fsm_bank_i = 0; fsm_bank_i < 8; fsm_bank_i = fsm_bank_i + 1)
                            raw_lane_result_index_r[fsm_bank_i] <=
                                raw_lane_result_index_r[fsm_bank_i] + 1'b1;
                        spu_raw_valid <= 1'b1;
                        spu_raw_lane_valid <= row_lane_valid_r;
                        raw_bundle_accepted_r <= 1'b0;
                    end else begin
                        if (result_writeback_fire) begin
                            result_writes_done_r <= 1'b1;
                            spu_raw_valid <= 1'b1;
                        end
                        if (raw_stream_fire) begin
                            spu_raw_valid <= 1'b0;
                            spu_raw_lane_valid <= 8'd0;
                            raw_bundle_accepted_r <= 1'b1;
                        end
                        if (result_writes_done_r &&
                            (raw_bundle_accepted_r || raw_stream_fire)) begin
                            if ((block_idx_r + 16'd1) < group_blocks_r) begin
                                // Next block of the same rows.
                                block_idx_r <= block_idx_r + 16'd1;
                                raw_group_issue_limit_r <= raw_group_issue_limit_r + 16'd2;
                                for (fsm_bank_i = 0; fsm_bank_i < 8; fsm_bank_i = fsm_bank_i + 1)
                                    raw_lane_result_index_r[fsm_bank_i] <=
                                        raw_lane_result_index_r[fsm_bank_i] + 1'b1;
                                if (raw_burst_mode && raw_burst_more_results) begin
                                    raw_burst_retired_r <= raw_burst_retired_r + 4'd1;
                                    state_r <= S_WAIT_RESULT;
                                end else begin
                                    raw_burst_blocks_r  <= 4'd0;
                                    raw_burst_retired_r <= 4'd0;
                                    if (raw_burst_mode) begin
                                        issue_block_idx_r <= issue_block_idx_r + 16'd1;
                                        raw_p2_issue_limit_r <=
                                            raw_p2_limit_for_block(block_idx_r + 16'd1, group_blocks_r);
                                    end
                                    state_r <= S_RUN;
                                end
                            end else begin
                                raw_burst_blocks_r  <= 4'd0;
                                raw_burst_retired_r <= 4'd0;
                                issue_block_idx_r <= 16'd0;
                                block_idx_r <= 16'd0;
                                raw_group_issue_limit_r <= Q8_BLOCK_BEATS_16;
                                if (next_row_idx >= active_rows_r) begin
                                    state_r <= S_DRAIN_RESULT;
                                end else begin
                                    row_idx_r <= next_row_idx;
                                    row_lane_valid_r <= make_row_lane_valid(
                                        next_row_idx, active_rows_r, pair_mode_r);
                                    read_beat_idx_r <= 16'd0;
                                    result_row_base_r <= result_row_base_r + raw_row_base_advance_r;
                                    for (fsm_bank_i = 0; fsm_bank_i < 8; fsm_bank_i = fsm_bank_i + 1)
                                        raw_lane_result_index_r[fsm_bank_i] <=
                                            result_row_base_r + raw_row_base_advance_r + raw_group_offset_r[fsm_bank_i];
                                    if (pair_mode_r || (row_idx_r[2:0] == 3'd7))
                                        weight_row_base_r <= weight_row_base_r + active_col_beats_r;
                                    raw_p2_issue_limit_r <= raw_p2_limit_for_block(16'd0, group_blocks_r);
                                    state_r <= S_RUN;
                                end
                            end
                        end
                    end
                end

                S_DRAIN_RESULT: begin
                    feed_valid_r <= 1'b0;
                    done_r       <= 1'b1;
                    done_bank_r  <= active_bank_r;
                    done_job_id_r <= active_job_id_r;
                    spu_raw_done <= 1'b1;
                    state_r      <= S_DONE;
                end

                S_DONE: begin
                    feed_valid_r <= 1'b0;
                    if (ctrl_start) begin
                        done_r              <= 1'b0;
                        error_r             <= 1'b0;
                        active_rows_r       <= cfg_rows;
                        active_col_beats_r  <= requested_col_beats;
                        group_mode_r        <= requested_group_mode;
                        int8_mode_reject_r <= requested_int8_mode;
                        pair_mode_r          <= requested_pair_mode;
                        group_blocks_r      <= requested_group_blocks;
                        active_bank_r        <= cfg_wr_bank;
                        active_job_id_r      <= cfg_job_id;
                        row_idx_r           <= 16'd0;
                        read_beat_idx_r     <= 16'd0;
                        read_req_valid_r    <= 1'b0;
                        block_idx_r         <= 16'd0;
                        raw_group_issue_limit_r <= Q8_BLOCK_BEATS_16;
                        issue_block_idx_r   <= 16'd0;
                        raw_burst_blocks_r  <= 4'd0;
                        raw_burst_retired_r <= 4'd0;
                        result_row_base_r   <= {RESULT_INDEX_WIDTH{1'b0}};
                        weight_row_base_r   <= {WEIGHT_LOCAL_ADDR_WIDTH{1'b0}};
                        state_r             <= S_VALIDATE;
                    end
                end

                S_ERROR: begin
                    feed_valid_r <= 1'b0;
                    if (ctrl_clear_done) begin
                        done_r  <= 1'b0;
                        error_r <= 1'b0;
                        state_r <= S_IDLE;
                    end else if (ctrl_start) begin
                        done_r             <= 1'b0;
                        error_r            <= 1'b0;
                        active_rows_r      <= cfg_rows;
                        active_col_beats_r <= requested_col_beats;
                        group_mode_r       <= requested_group_mode;
                        int8_mode_reject_r <= requested_int8_mode;
                        pair_mode_r        <= requested_pair_mode;
                        group_blocks_r     <= requested_group_blocks;
                        active_bank_r      <= cfg_wr_bank;
                        active_job_id_r    <= cfg_job_id;
                        row_idx_r          <= 16'd0;
                        read_beat_idx_r    <= 16'd0;
                        read_req_valid_r   <= 1'b0;
                        block_idx_r        <= 16'd0;
                        raw_group_issue_limit_r <= Q8_BLOCK_BEATS_16;
                        issue_block_idx_r  <= 16'd0;
                        raw_burst_blocks_r <= 4'd0;
                        raw_burst_retired_r <= 4'd0;
                        result_row_base_r  <= {RESULT_INDEX_WIDTH{1'b0}};
                        weight_row_base_r  <= {WEIGHT_LOCAL_ADDR_WIDTH{1'b0}};
                        state_r            <= S_VALIDATE;
                    end
                end

                default: begin
                    state_r <= S_IDLE;
                end
            endcase
        end
    end

endmodule

// ---------------------------------------------------------------------------
// GEMV_Weight_Port2_Map
// Address map for the port 2 (s01_axi) compact ODD weight stream.
// Word index i in the port 2 window carries global row pair 2q+1:
//   q = (i >> 1) / col_beats, beat = (i >> 1) % col_beats, parity = i[0]
//   leaf row slot = {q[0], 1'b1, parity}
//   leaf address  = (q >> 1) * col_beats + beat
// Latency from in_valid to out_valid equals the port 1 path from wr_pipe
// to weight_map_valid_r: 1 input stage + 14 divider stages + delta + base +
// map.  busy_bank[b] is high while any stage holds a write for top bank b.
// ---------------------------------------------------------------------------
module GEMV_Weight_Port2_Map #(
    parameter integer AXI_DATA_WIDTH   = 128,
    parameter integer MAX_COL_BEATS    = 128,
    parameter integer LOCAL_ADDR_WIDTH = 12
) (
    input  wire                          CLK,
    input  wire                          RST,
    input  wire                          in_valid,
    input  wire [13:0]                   in_index,
    input  wire                          in_bank,
    input  wire [15:0]                   in_col_beats,
    input  wire [AXI_DATA_WIDTH-1:0]     in_data,
    input  wire [(AXI_DATA_WIDTH/8)-1:0] in_strb,
    output reg                           out_valid,
    output reg  [2:0]                    out_slot,
    output reg  [LOCAL_ADDR_WIDTH-1:0]   out_addr,
    output reg                           out_bank,
    output wire [AXI_DATA_WIDTH-1:0]     out_data,
    output wire [(AXI_DATA_WIDTH/8)-1:0] out_strb,
    output wire [1:0]                    busy_bank
);
    localparam integer DIV_STAGES = 14;
    // Data and strobe ride beside the address stages: input, 14 divider
    // stages, delta, base and map = 18 registers.
    localparam integer DATA_DELAY = DIV_STAGES + 4;
    localparam [15:0] MAX_COL_BEATS_16 = MAX_COL_BEATS;
    localparam integer STRB_WIDTH = AXI_DATA_WIDTH / 8;

    // Input stage.
    reg        in_valid_r;
    reg [13:0] in_index_r;
    reg        in_bank_r;
    reg [15:0] in_col_beats_r;

    // All stages: only the valid bits have a reset, they qualify the rest.
    always @(posedge CLK) begin
        in_index_r     <= in_index;
        in_bank_r      <= in_bank;
        in_col_beats_r <= in_col_beats;
    end

    // Data/strobe delay line, no reset (only qualified by out_valid).
    reg [AXI_DATA_WIDTH-1:0] data_sr [0:DATA_DELAY-1];
    reg [STRB_WIDTH-1:0]     strb_sr [0:DATA_DELAY-1];
    integer sr_i;
    always @(posedge CLK) begin
        data_sr[0] <= in_data;
        strb_sr[0] <= in_strb;
        for (sr_i = 1; sr_i < DATA_DELAY; sr_i = sr_i + 1) begin
            data_sr[sr_i] <= data_sr[sr_i-1];
            strb_sr[sr_i] <= strb_sr[sr_i-1];
        end
    end
    assign out_data = data_sr[DATA_DELAY-1];
    assign out_strb = strb_sr[DATA_DELAY-1];

    // Divider: quotient of q_in = {1'b0, index[13:1]} by col_beats.
    reg        div_valid_r     [0:DIV_STAGES-1];
    reg [7:0]  div_rem_r       [0:DIV_STAGES-1];
    reg [13:0] div_pair_r      [0:DIV_STAGES-1];
    reg [13:0] div_q_r         [0:DIV_STAGES-1];
    reg [7:0]  div_col_beats_r [0:DIV_STAGES-1];
    reg        div_parity_r    [0:DIV_STAGES-1];
    reg        div_bank_r      [0:DIV_STAGES-1];

    wire div_input_valid = in_valid_r && (in_col_beats_r != 16'd0) &&
                           (in_col_beats_r <= MAX_COL_BEATS_16);
    // Stage 0 handles quotient bit 13; the dividend's bit 13 is always 0.
    wire [7:0] div_s0_trial = 8'd0;
    wire div_s0_ge = (div_s0_trial >= in_col_beats_r[7:0]);

    always @(posedge CLK) begin
        div_rem_r[0]       <= div_s0_ge ? (div_s0_trial - in_col_beats_r[7:0]) :
                                          div_s0_trial;
        div_pair_r[0]      <= div_s0_ge ? 14'h2000 : 14'd0;
        div_q_r[0]         <= {1'b0, in_index_r[13:1]};
        div_col_beats_r[0] <= in_col_beats_r[7:0];
        div_parity_r[0]    <= in_index_r[0];
        div_bank_r[0]      <= in_bank_r;
    end

    genvar div_g;
    generate
        for (div_g = 1; div_g < DIV_STAGES; div_g = div_g + 1) begin : GEN_P2_DIV
            localparam integer Q_BIT = DIV_STAGES - 1 - div_g;
            localparam [13:0] QUOT_BIT = (14'd1 << Q_BIT);
            wire [7:0] trial = {div_rem_r[div_g-1][6:0], div_q_r[div_g-1][Q_BIT]};
            wire ge = (trial >= div_col_beats_r[div_g-1]);
            always @(posedge CLK) begin
                div_rem_r[div_g]       <= ge ? (trial - div_col_beats_r[div_g-1]) : trial;
                div_pair_r[div_g]      <= ge ? (div_pair_r[div_g-1] | QUOT_BIT) :
                                               div_pair_r[div_g-1];
                div_q_r[div_g]         <= div_q_r[div_g-1];
                div_col_beats_r[div_g] <= div_col_beats_r[div_g-1];
                div_parity_r[div_g]    <= div_parity_r[div_g-1];
                div_bank_r[div_g]      <= div_bank_r[div_g-1];
            end
        end
    endgenerate

    // delta = q_in - rem = pair * col_beats.
    reg        delta_valid_r;
    reg [13:0] delta_r;
    reg [13:0] delta_pair_r;
    reg [7:0]  delta_rem_r;
    reg [7:0]  delta_col_beats_r;
    reg        delta_parity_r;
    reg        delta_bank_r;
    always @(posedge CLK) begin
        delta_r           <= div_q_r[DIV_STAGES-1] - div_rem_r[DIV_STAGES-1];
        delta_pair_r      <= div_pair_r[DIV_STAGES-1];
        delta_rem_r       <= div_rem_r[DIV_STAGES-1];
        delta_col_beats_r <= div_col_beats_r[DIV_STAGES-1];
        delta_parity_r    <= div_parity_r[DIV_STAGES-1];
        delta_bank_r      <= div_bank_r[DIV_STAGES-1];
    end

    // base = (pair >> 1) * col_beats.
    reg                        base_valid_r;
    reg [LOCAL_ADDR_WIDTH-1:0] base_r;
    reg [7:0]                  base_rem_r;
    reg                        base_pair0_r;
    reg                        base_parity_r;
    reg                        base_bank_r;
    always @(posedge CLK) begin
        base_r <= (delta_r -
                   (delta_pair_r[0] ? {6'd0, delta_col_beats_r} : 14'd0)) >> 1;
        base_rem_r    <= delta_rem_r;
        base_pair0_r  <= delta_pair_r[0];
        base_parity_r <= delta_parity_r;
        base_bank_r   <= delta_bank_r;

        out_slot <= {base_pair0_r, 1'b1, base_parity_r};
        out_addr <= base_r + base_rem_r;
        out_bank <= base_bank_r;
    end

    integer valid_i;
    always @(posedge CLK) begin
        if (!RST) begin
            in_valid_r <= 1'b0;
            for (valid_i = 0; valid_i < DIV_STAGES; valid_i = valid_i + 1)
                div_valid_r[valid_i] <= 1'b0;
            delta_valid_r <= 1'b0;
            base_valid_r  <= 1'b0;
            out_valid     <= 1'b0;
        end else begin
            in_valid_r <= in_valid;
            div_valid_r[0] <= div_input_valid;
            for (valid_i = 1; valid_i < DIV_STAGES; valid_i = valid_i + 1)
                div_valid_r[valid_i] <= div_valid_r[valid_i-1];
            delta_valid_r <= div_valid_r[DIV_STAGES-1];
            base_valid_r  <= delta_valid_r;
            out_valid     <= base_valid_r;
        end
    end

    // Per top bank busy over every stage that still holds a write.
    reg [1:0] busy_r;
    integer busy_i;
    always @* begin
        busy_r = 2'b00;
        if (in_valid_r)
            busy_r[in_bank_r] = 1'b1;
        for (busy_i = 0; busy_i < DIV_STAGES; busy_i = busy_i + 1)
            if (div_valid_r[busy_i])
                busy_r[div_bank_r[busy_i]] = 1'b1;
        if (delta_valid_r)
            busy_r[delta_bank_r] = 1'b1;
        if (base_valid_r)
            busy_r[base_bank_r] = 1'b1;
        if (out_valid)
            busy_r[out_bank] = 1'b1;
    end
    assign busy_bank = busy_r;
endmodule
