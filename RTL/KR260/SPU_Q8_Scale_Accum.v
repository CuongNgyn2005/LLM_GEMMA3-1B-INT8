/*
 *-----------------------------------------------------------------------------
 * Module      : SPU_Q8_Scale_Accum
 * Description : Scale-aware accumulator for Q8_0 raw dot-product blocks.
 *
 * Each accepted entry represents one VPU raw INT32 dot product and its Q8_0
 * activation/weight scales:
 *
 *     contribution = raw * fp16_to_q0_32(d_a) * fp16_to_q0_32(d_w)
 *
 * The accumulator output is signed Q16.16 fixed-point.  The product scale is
 * held internally as Q0.32.  Negative, NaN and infinity FP16 scales are
 * rejected; zero scale is valid and contributes zero.
 *
 * Throughput note: the exact 11x11 significand product and exponent-shift sum
 * are captured directly on the accepted start edge.  The exact signed
 * 32x64-bit raw product is built from eight registered 16x16 products, two
 * pair sums and a final join, so every multiply fits one DSP between two
 * registers.  The accepted-start interval is five clocks, and entry_done of a
 * non-final entry is raised one clock early.
 *
 * Reset clears the state, flags and outputs only.  The arithmetic pipeline has
 * no reset and no enable: its operands change only on an accepted start.
 *-----------------------------------------------------------------------------
 */

`timescale 1ns/1ps

module SPU_Q8_Scale_Accum #(
    parameter integer ROW_ID_WIDTH     = 16,
    parameter integer MAX_ROWS         = 256,
    parameter integer ACC_WIDTH        = 64,
    parameter integer FIXED_FRAC_BITS  = 16
) (
    input  wire                              clk,
    input  wire                              resetn,
    input  wire                              start,

    input  wire signed [31:0]                raw_in,
    input  wire [15:0]                       act_scale_fp16,
    input  wire [15:0]                       weight_scale_fp16,
    input  wire [ROW_ID_WIDTH-1:0]           row_id,
    input  wire                              clear_accum,
    input  wire                              last_block,

    output wire                              busy,
    output reg                               entry_done,
    output reg                               out_valid,
    output reg  [ROW_ID_WIDTH-1:0]           out_row_id,
    output reg  signed [ACC_WIDTH-1:0]       out_accum_q16,
    output reg                               error,
    output reg  [3:0]                        error_code
);

    // tb_AI_IP_top reads state_r and expects S_IDLE = 0 and S_ACCUM = 4.
    localparam [2:0] S_IDLE          = 3'd0;
    localparam [2:0] S_PRODUCT_ALIGN = 3'd2;
    localparam [2:0] S_RAW_MUL       = 3'd3;
    localparam [2:0] S_ACCUM         = 3'd4;
    localparam [2:0] S_RAW_PAIR      = 3'd5;
    localparam [2:0] S_RAW_JOIN      = 3'd6;

    localparam [3:0] ERR_NONE      = 4'd0;
    localparam [3:0] ERR_BAD_SCALE = 4'd1;
    localparam [3:0] ERR_ROW_RANGE = 4'd2;

    reg [2:0] state_r;

    reg signed [31:0] raw_r;
    reg [ROW_ID_WIDTH-1:0] row_id_r;
    reg last_block_r;
    reg clear_accum_r;
    reg pending_error_r;

    reg [21:0] product_scale_sig_r;
    reg [6:0] product_scale_shift_r;

    // Keep this register in fabric flip-flops.  If synthesis absorbs it into
    // the A/B input of the multipliers below, the alignment shifter has to
    // reach the distant DSP input in the same clock.
    (* dont_touch = "yes" *) reg [63:0] product_scale_q32_r;

    // raw = raw_hi * 2^16 + raw_lo (raw_hi signed, raw_lo unsigned), times each
    // 16-bit slice of the scale.  Splitting raw keeps each product inside one
    // DSP; a 32-bit raw operand would cascade two DSPs in one clock.
    (* use_dsp = "yes" *) reg signed [32:0] partial_hi_r [0:3];
    (* use_dsp = "yes" *) reg        [31:0] partial_lo_r [0:3];
    reg signed [64:0] contribution_pair0_r;
    reg signed [64:0] contribution_pair1_r;
    reg signed [96:0] contribution_full_r;

    (* ram_style = "block" *) reg signed [ACC_WIDTH-1:0] accum_mem [0:MAX_ROWS-1];
    reg signed [ACC_WIDTH-1:0] accum_prev_r;

    function fp16_is_nonnegative_finite;
        input [15:0] value;
        begin
            fp16_is_nonnegative_finite =
                (value[15] == 1'b0) && (value[14:10] != 5'h1f);
        end
    endfunction

    // Exact significand used by fp16_to_q0_32:
    //   normal    -> {1, frac}
    //   subnormal -> {0, frac}
    function [10:0] fp16_q32_significand;
        input [15:0] value;
        begin
            fp16_q32_significand =
                (value[14:10] == 5'd0) ? {1'b0, value[9:0]} :
                                         {1'b1, value[9:0]};
        end
    endfunction

    // For finite nonnegative FP16 values:
    //   fp16_to_q0_32(value) = significand << q32_shift
    function [5:0] fp16_q32_shift;
        input [15:0] value;
        begin
            fp16_q32_shift =
                (value[14:10] == 5'd0) ? 6'd8 :
                                         ({1'b0, value[14:10]} + 6'd7);
        end
    endfunction

    // Evaluated on the input ports and captured by the accepted start edge.
    (* use_dsp = "yes" *) wire [21:0] start_product_scale_sig_w =
        fp16_q32_significand(act_scale_fp16) *
        fp16_q32_significand(weight_scale_fp16);
    wire [6:0] start_product_scale_shift_w =
        {1'b0, fp16_q32_shift(act_scale_fp16)} +
        {1'b0, fp16_q32_shift(weight_scale_fp16)};

    wire [63:0] product_scale_sig_ext_w = {42'd0, product_scale_sig_r};
    wire [63:0] product_scale_aligned_w =
        (product_scale_shift_r >= 7'd32) ?
            (product_scale_sig_ext_w << (product_scale_shift_r - 7'd32)) :
            (product_scale_sig_ext_w >> (7'd32 - product_scale_shift_r));

    // slice0 + slice1 * 2^16 (and slice2 + slice3 * 2^16).  The high product of
    // the upper slice and the low product of the lower slice do not overlap, so
    // each pair is one three-operand addition with no rounding or truncation.
    wire signed [64:0] contribution_pair0_w =
        $signed({partial_hi_r[1], partial_lo_r[0]}) +
        $signed({{16{partial_hi_r[0][32]}}, partial_hi_r[0], 16'd0}) +
        $signed({17'd0, partial_lo_r[1], 16'd0});
    wire signed [64:0] contribution_pair1_w =
        $signed({partial_hi_r[3], partial_lo_r[2]}) +
        $signed({{16{partial_hi_r[2][32]}}, partial_hi_r[2], 16'd0}) +
        $signed({17'd0, partial_lo_r[3], 16'd0});
    wire signed [96:0] contribution_pair0_ext_w =
        {{32{contribution_pair0_r[64]}}, contribution_pair0_r};
    wire signed [96:0] contribution_pair1_ext_w =
        {{32{contribution_pair1_r[64]}}, contribution_pair1_r};
    wire signed [96:0] contribution_join_w =
        contribution_pair0_ext_w + (contribution_pair1_ext_w <<< 32);
    wire signed [96:0] contribution_shifted_w =
        contribution_full_r >>> (32 - FIXED_FRAC_BITS);
    wire signed [ACC_WIDTH-1:0] contribution_shifted_q16_w =
        contribution_shifted_w[ACC_WIDTH-1:0];
    wire signed [ACC_WIDTH-1:0] accum_next_w =
        accum_prev_r + contribution_shifted_q16_w;

    wire start_scale_ok_w = fp16_is_nonnegative_finite(act_scale_fp16) &&
                            fp16_is_nonnegative_finite(weight_scale_fp16);
    wire start_row_ok_w   = (row_id < MAX_ROWS);

    // A new entry is taken in S_IDLE, or back to back while a non-final entry
    // commits in S_ACCUM.
    wire start_accept_w = start && ((state_r == S_IDLE) ||
                                    ((state_r == S_ACCUM) && !last_block_r));
    wire commit_w = (state_r == S_ACCUM) && !pending_error_r;

    assign busy = (state_r != S_IDLE);

    // -------------------------------------------------------------------------
    // Data path.  A rejected entry also passes through it, but commit_w keeps
    // its value away from the accumulator RAM and from the outputs.
    // -------------------------------------------------------------------------
    integer slice_i;
    always @(posedge clk) begin
        if (start_accept_w) begin
            raw_r                 <= raw_in;
            row_id_r              <= row_id;
            clear_accum_r         <= clear_accum;
            product_scale_sig_r   <= start_product_scale_sig_w;
            product_scale_shift_r <= start_product_scale_shift_w;
        end

        product_scale_q32_r <= product_scale_aligned_w;             // S_PRODUCT_ALIGN
        for (slice_i = 0; slice_i < 4; slice_i = slice_i + 1) begin // S_RAW_MUL
            partial_hi_r[slice_i] <= $signed(raw_r[31:16]) *
                $signed({1'b0, product_scale_q32_r[16*slice_i +: 16]});
            partial_lo_r[slice_i] <= raw_r[15:0] *
                product_scale_q32_r[16*slice_i +: 16];
        end
        contribution_pair0_r <= contribution_pair0_w;               // S_RAW_PAIR
        contribution_pair1_r <= contribution_pair1_w;
        contribution_full_r  <= contribution_join_w;                // S_RAW_JOIN
    end

    // Accumulator RAM.  The preceding entry commits in S_ACCUM, one clock
    // before the next entry's read in S_PRODUCT_ALIGN, so consecutive entries
    // of one row need no bypass.
    // A commit on the edge of a reset may still store its partial sum; the row
    // is overwritten by the first block (clear_accum) of the next job.
    always @(posedge clk) begin
        if (commit_w)
            accum_mem[row_id_r] <= accum_next_w;
        if (state_r == S_PRODUCT_ALIGN)
            accum_prev_r <= clear_accum_r ? {ACC_WIDTH{1'b0}} : accum_mem[row_id_r];
    end

    // -------------------------------------------------------------------------
    // Control and outputs
    // -------------------------------------------------------------------------
    always @(posedge clk) begin
        if (!resetn) begin
            state_r         <= S_IDLE;
            last_block_r    <= 1'b0;
            pending_error_r <= 1'b0;
            entry_done      <= 1'b0;
            out_valid       <= 1'b0;
            out_row_id      <= {ROW_ID_WIDTH{1'b0}};
            out_accum_q16   <= {ACC_WIDTH{1'b0}};
            error           <= 1'b0;
            error_code      <= ERR_NONE;
        end else begin
            entry_done <= 1'b0;
            out_valid  <= 1'b0;

            case (state_r)
                S_IDLE:          state_r <= S_IDLE;
                S_PRODUCT_ALIGN: state_r <= S_RAW_MUL;
                S_RAW_MUL:       state_r <= S_RAW_PAIR;
                S_RAW_PAIR:      state_r <= S_RAW_JOIN;
                S_RAW_JOIN: begin
                    // Valid and rejected entries retire on the same boundary.
                    entry_done <= !last_block_r;
                    state_r    <= S_ACCUM;
                end
                S_ACCUM: begin
                    entry_done <= last_block_r;
                    if (commit_w && last_block_r) begin
                        out_valid     <= 1'b1;
                        out_row_id    <= row_id_r;
                        out_accum_q16 <= accum_next_w;
                    end
                    state_r <= S_IDLE;
                end
                default:         state_r <= S_IDLE;
            endcase

            if (start_accept_w) begin
                last_block_r    <= last_block;
                pending_error_r <= !start_scale_ok_w || !start_row_ok_w;
                error           <= !start_scale_ok_w || !start_row_ok_w;
                error_code      <= !start_scale_ok_w ? ERR_BAD_SCALE :
                                   !start_row_ok_w   ? ERR_ROW_RANGE : ERR_NONE;
                state_r         <= S_PRODUCT_ALIGN;
            end
        end
    end

endmodule
