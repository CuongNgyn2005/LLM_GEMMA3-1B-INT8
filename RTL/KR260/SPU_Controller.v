/*
 *-----------------------------------------------------------------------------
 * Module      : SPU_Controller
 * Description : FP32 command engine of the Scalar Processing Unit
 *               (TASK exp1 section 3.3 / 3.4).
 *
 *   0x10 RMSNORM_MUL  y = f32(f32(x*scale)*w), scale from an f64 sequential
 *                     sum of f32(x*x) (ggml rms_norm + mul).
 *   0x11 ROPE_NEOX    3 FORM variants of the rotation (AUX1[17:16]).
 *   0x12 SOFTMAX      scale, optional mask, ggml_v_expf, f64 group sum.
 *   0x13 GEGLU        fp16 GELU table lookup (SPU_WIN_GELU) times b.
 *
 * Every arithmetic step is one of the SPU_Lib / SPU_Expf units
 * (IEEE RNE, subnormals), so the result is bit-exact to spu_golden.c.  All
 * pipelined units run with ce = 1; work is gated only by in_valid / start.
 * All latencies come from SPU_Lib_lat.vh.  Every unit input goes
 * through one operand register, except the accumulator feedback.
 *
 * Errors (error = 1, done = 1): 1 BAD_MODE (old modes 1-6, 0x7F, any other
 * value, ROPE FORM 3), 2 BAD_LENGTH, 3 RANGE, 5 STREAM_BUSY (start while the
 * VPU stream owns the SPU).
 *
 * Memory: SPU_IN through the SPU_Local_Memory core port (read only, 1-cycle
 * latency, aligned here to MEM_LAT); INB/OUT/ROPE/MASK/GELU through
 * SPU_Memory (MEM_LAT read latency).
 *-----------------------------------------------------------------------------
 */

`timescale 1ns/1ps

// Valid/tag delay line with synchronous reset (flushes on soft reset).
module SPU_Ctl_VDelay #(
    parameter integer W = 1,
    parameter integer D = 1
) (
    input  wire         clk,
    input  wire         resetn,
    input  wire [W-1:0] d,
    output wire [W-1:0] q
);
    generate
        if (D == 0) begin : g_wire
            assign q = d;
        end else begin : g_reg
            reg [W-1:0] r [0:D-1];
            integer i;
            always @(posedge clk) begin
                if (!resetn) begin
                    for (i = 0; i < D; i = i + 1)
                        r[i] <= {W{1'b0}};
                end else begin
                    r[0] <= d;
                    for (i = 1; i < D; i = i + 1)
                        r[i] <= r[i-1];
                end
            end
            assign q = r[D-1];
        end
    endgenerate
endmodule

module SPU_Controller #(
    parameter integer AXI_DATA_WIDTH   = 128,
    parameter integer WORD_DEPTH       = 4096,
    parameter integer SCALE_ACCUM_ROWS = 256,
    parameter integer MEM_LAT          = 3
) (
    input  wire                              clk,
    input  wire                              resetn,

    input  wire                              start,
    input  wire                              clear_done,
    input  wire                              soft_reset,
    input  wire                              stream_locked,
    input  wire [7:0]                        mode,
    input  wire [31:0]                       len,
    input  wire [31:0]                       aux0,
    input  wire [31:0]                       aux1,
    input  wire [31:0]                       aux2,
    input  wire [31:0]                       aux3,

    output wire                              busy,
    output reg                               done,
    output reg                               error,
    output reg  [7:0]                        error_code,

    // SPU_IN (SPU_Local_Memory core port), read only.
    output reg                               mem_en,
    output wire                              mem_we,
    output wire [1:0]                        mem_region,
    output reg  [31:0]                       mem_index,
    output wire [AXI_DATA_WIDTH-1:0]         mem_wdata,
    output wire [(AXI_DATA_WIDTH/8)-1:0]     mem_wstrb,
    input  wire [AXI_DATA_WIDTH-1:0]         mem_rdata,

    // SPU_Memory controller ports.
    output wire                              inb_en,
    output wire [11:0]                       inb_idx,
    input  wire [127:0]                      inb_data,
    output wire                              outa_en,
    output wire                              outa_we,
    output wire [11:0]                       outa_idx,
    output wire [15:0]                       outa_be,
    output wire [127:0]                      outa_wdata,
    input  wire [127:0]                      outa_data,
    output reg                               outb_we,
    output reg  [11:0]                       outb_idx,
    output reg  [15:0]                       outb_be,
    output reg  [127:0]                      outb_wdata,
    output reg                               rope_en,
    output reg  [6:0]                        rope_idx,
    input  wire [127:0]                      rope_data,
    output reg                               mask_en,
    output reg  [6:0]                        mask_idx,
    input  wire [127:0]                      mask_data,
    output wire [3:0]                        gelu_en,
    output wire [4*13-1:0]                   gelu_idx,
    input  wire [4*128-1:0]                  gelu_data
);
`include "SPU_Lib_lat.vh"

    // ------------------------------------------------------------------
    // Constants
    // ------------------------------------------------------------------
    localparam integer M  = MEM_LAT;
    localparam integer ML = SPU_FP32_MUL_LAT;
    localparam integer FL = SPU_FP32_FMA_LAT;
    localparam integer AL = SPU_FP64_ACC_LAT;
    localparam integer TL = SPU_FP32_TOF16_LAT;
    localparam integer HL = SPU_F16_TOF32_LAT;
    localparam integer XL = SPU_EXPF_LAT;
    // RMS pass 1 interleaves up to AL rows so that the f64 sum of one row
    // is fed back exactly AL cycles after its previous element.
    localparam integer RMS_G = AL;
    // SOFTMAX pass 2 interleaves up to SM_G rows, 4 elements per row per
    // round; a round lasts max(4*G, AL) cycles.
    localparam integer SM_G  = (AL + 3) / 4;

    localparam [7:0] MODE_RMS   = 8'h10;
    localparam [7:0] MODE_ROPE  = 8'h11;
    localparam [7:0] MODE_SM    = 8'h12;
    localparam [7:0] MODE_GEG   = 8'h13;

    localparam [7:0] ERR_NONE        = 8'd0;
    localparam [7:0] ERR_BAD_MODE    = 8'd1;
    localparam [7:0] ERR_BAD_LENGTH  = 8'd2;
    localparam [7:0] ERR_RANGE       = 8'd3;
    localparam [7:0] ERR_STREAM_BUSY = 8'd5;

    localparam [2:0] K_RMS1 = 3'd0;
    localparam [2:0] K_RMS2 = 3'd1;
    localparam [2:0] K_ROPE = 3'd2;
    localparam [2:0] K_SM1  = 3'd3;
    localparam [2:0] K_SM2  = 3'd4;
    localparam [2:0] K_SM3  = 3'd5;
    localparam [2:0] K_GEG  = 3'd6;

    localparam [31:0] F_ONE    = 32'h3F80_0000;
    localparam [31:0] F_NEGINF = 32'hFF80_0000;

    localparam [4:0] S_IDLE  = 5'd0;
    localparam [4:0] S_CHK1  = 5'd1;
    localparam [4:0] S_CHK2  = 5'd2;
    localparam [4:0] S_R1    = 5'd3;
    localparam [4:0] S_R1W   = 5'd4;
    localparam [4:0] S_T0    = 5'd5;
    localparam [4:0] S_T1    = 5'd6;
    localparam [4:0] S_T2    = 5'd7;
    localparam [4:0] S_T3    = 5'd8;
    localparam [4:0] S_T4    = 5'd9;
    localparam [4:0] S_T5    = 5'd10;
    localparam [4:0] S_T6    = 5'd11;
    localparam [4:0] S_T7    = 5'd12;
    localparam [4:0] S_R2    = 5'd13;
    localparam [4:0] S_P     = 5'd14;
    localparam [4:0] S_G     = 5'd15;
    localparam [4:0] S_S1    = 5'd16;
    localparam [4:0] S_S1W   = 5'd17;
    localparam [4:0] S_S2    = 5'd18;
    localparam [4:0] S_S2W   = 5'd19;
    localparam [4:0] S_SR0   = 5'd20;
    localparam [4:0] S_SR1   = 5'd21;
    localparam [4:0] S_S3    = 5'd22;
    localparam [4:0] S_DRAIN = 5'd23;
    localparam [4:0] S_DONE  = 5'd24;
    localparam [4:0] S_ERROR = 5'd25;

    // ------------------------------------------------------------------
    // fp32 helpers (bit level, exact)
    // ------------------------------------------------------------------
    function f_isnan;
        input [31:0] x;
        f_isnan = (&x[30:23]) && (|x[22:0]);
    endfunction
    function [31:0] f_neg;
        input [31:0] x;
        f_neg = {~x[31], x[30:0]};
    endfunction
    // softmax step 1 mask: bit 0 -> -inf, bit 1 -> f32(w + 0.0)
    function [31:0] f_mask;
        input [31:0] w;
        input        en;
        input        bit_used;
        begin
            if (!en)
                f_mask = w;
            else if (!bit_used)
                f_mask = F_NEGINF;
            else if (w == 32'h8000_0000)
                f_mask = 32'h0000_0000;
            else if (f_isnan(w))
                f_mask = 32'h7FC0_0000;
            else
                f_mask = w;
        end
    endfunction
    // IEEE b > a for non-NaN operands (+0 == -0)
    function f_gt;
        input [31:0] b;
        input [31:0] a;
        begin
            if ((a[30:0] == 31'd0) && (b[30:0] == 31'd0))
                f_gt = 1'b0;
            else if (b[31] != a[31])
                f_gt = !b[31];
            else if (!b[31])
                f_gt = (b[30:0] > a[30:0]);
            else
                f_gt = (b[30:0] < a[30:0]);
        end
    endfunction
    // first-maximum combine, a earlier than b; {empty, value}; empty = NaN
    function [32:0] f_cmb;
        input [31:0] a;
        input        ea;
        input [31:0] b;
        input        eb;
        begin
            if (eb)
                f_cmb = {ea, a};
            else if (ea)
                f_cmb = {1'b0, b};
            else
                f_cmb = {1'b0, (f_gt(b, a) ? b : a)};
        end
    endfunction

    // ------------------------------------------------------------------
    // Command registers and FSM state
    // ------------------------------------------------------------------
    reg [4:0]  state_r;
    reg        busy_r;
    reg [7:0]  mode_r;
    reg [31:0] len_r;
    reg [31:0] aux0_r, aux1_r, aux2_r;
    reg        lock_r;
    reg [29:0] prod_r;          // rows * n
    reg        big_r;           // rows or n above 16384
    reg [15:0] rows_r;
    reg [15:0] n_r;
    reg [12:0] wpr_r;           // words per row = n / 4
    reg [63:0] nf64_r;
    reg [31:0] eps_r, scale_r;
    reg        set_r;
    reg [1:0]  form_r;
    reg        mask_en_r;
    reg [15:0] exp_wr_r;
    reg [15:0] wr_cnt_r;

    reg [15:0] r0_r;            // first row of the current group
    reg [4:0]  g_r;             // rows in the current group
    reg [15:0] gbase_r;         // word index of row r0
    reg [4:0]  s_r;             // slot / row within group
    reg [15:0] k_r;             // element (RMS1) or word (others) counter
    reg [15:0] base_r;          // word index of the current row
    reg [1:0]  lane_r;
    reg [5:0]  t_r;             // softmax round position
    reg [5:0]  rlen_m1_r;       // softmax round length - 1
    reg        ph_r;            // rope phase
    reg [4:0]  ts_r;            // tail / reciprocal row
    reg [4:0]  sum_cnt_r;
    reg [4:0]  max_cnt_r;
    reg [11:0] rb_r [0:SM_G-1];

    reg [63:0] sums_r   [0:RMS_G-1];
    reg [31:0] scales_r [0:RMS_G-1];
    reg [31:0] maxs_r   [0:SM_G-1];
    reg [31:0] invs_r   [0:SM_G-1];
    reg [63:0] acch_r   [0:3];
    reg [31:0] mean_r, sv_r, rt_r;

    assign busy = busy_r;
    assign mem_we = 1'b0;
    assign mem_region = 2'd0;
    assign mem_wdata = {AXI_DATA_WIDTH{1'b0}};
    assign mem_wstrb = {(AXI_DATA_WIDTH/8){1'b0}};

    // Units are reset by resetn and by soft_reset (flushes every pipeline).
    reg ures_n;
    always @(posedge clk) ures_n <= resetn && !soft_reset;

    // ------------------------------------------------------------------
    // Issue stage (cycle c): memory requests plus the tag that follows them
    // ------------------------------------------------------------------
    reg        is_v;
    reg [2:0]  is_k;
    reg [4:0]  is_s;
    reg [1:0]  is_lane;
    reg        is_first, is_last, is_phase;
    reg [11:0] is_oidx, is_oidx2, is_widx;
    reg [4:0]  is_bit;
    reg        sm3_rd_r;
    reg [11:0] sm3_idx_r;

    // ------------------------------------------------------------------
    // Stage D = c + M: tag and aligned memory data
    // ------------------------------------------------------------------
    wire        d_v;
    wire [2:0]  d_k;
    wire [4:0]  d_s;
    wire [1:0]  d_lane;
    wire        d_first, d_last, d_phase;
    wire [11:0] d_oidx, d_oidx2;
    wire [4:0]  d_bit;
    SPU_Ctl_VDelay #(.W(1), .D(M)) u_d_v (.clk(clk), .resetn(ures_n), .d(is_v), .q(d_v));
    SPU_FP_Delay #(.W(3+5+2+3+12+12+5), .D(M)) u_d_tag (
        .clk(clk), .ce(1'b1),
        .d({is_k, is_s, is_lane, is_first, is_last, is_phase, is_oidx, is_oidx2, is_bit}),
        .q({d_k, d_s, d_lane, d_first, d_last, d_phase, d_oidx, d_oidx2, d_bit}));
    wire [127:0] in_d;
    SPU_FP_Delay #(.W(128), .D(M-1)) u_in_al (.clk(clk), .ce(1'b1), .d(mem_rdata), .q(in_d));

    wire d_rms1 = d_v && (d_k == K_RMS1);
    wire d_rms2 = d_v && (d_k == K_RMS2);
    wire d_rope = d_v && (d_k == K_ROPE);
    wire d_sm1  = d_v && (d_k == K_SM1);
    wire d_sm2  = d_v && (d_k == K_SM2);
    wire d_sm3  = d_v && (d_k == K_SM3);
    wire d_geg  = d_v && (d_k == K_GEG);
    wire [31:0] in_lane = in_d[32*d_lane +: 32];
    wire [3:0]  mask4   = mask_data[4*d_bit +: 4];
    wire        mbit    = mask4[d_lane];

    // ------------------------------------------------------------------
    // Unit pool
    // ------------------------------------------------------------------
    reg  [7:0]     m_v;
    reg  [8*32-1:0] m_a, m_b;
    wire [7:0]     m_ov;
    wire [8*32-1:0] m_y;
    reg  [3:0]     f_v;
    reg  [4*32-1:0] f_a, f_b, f_c;
    wire [3:0]     f_ov;
    wire [4*32-1:0] f_y;
    reg  [3:0]     tf_v;
    reg  [4*32-1:0] tf_a;
    wire [3:0]     tf_ov;
    wire [4*16-1:0] tf_y;
    reg  [3:0]     hf_v;
    reg  [4*16-1:0] hf_h;
    wire [3:0]     hf_ov;
    wire [4*32-1:0] hf_y;
    reg            ex_v;
    reg  [31:0]    ex_x;
    wire           ex_ov;
    wire [31:0]    ex_y;
    reg            acc_v_r, acc_first_r, acc_last_r;
    reg  [4:0]     acc_s_r;
    reg  [31:0]    acc_x_r;
    wire           acc_ov;
    wire [63:0]    acc_y;
    wire [4:0]     acc_os;
    wire           acc_olast;

    genvar gi;
    generate
        for (gi = 0; gi < 8; gi = gi + 1) begin : g_mul
            SPU_FP32_Mul u_mul (
                .clk(clk), .resetn(ures_n), .ce(1'b1), .in_valid(m_v[gi]),
                .a(m_a[32*gi +: 32]), .b(m_b[32*gi +: 32]),
                .out_valid(m_ov[gi]), .y(m_y[32*gi +: 32]));
        end
        for (gi = 0; gi < 4; gi = gi + 1) begin : g_fma
            SPU_FP32_FMA u_fma (
                .clk(clk), .resetn(ures_n), .ce(1'b1), .in_valid(f_v[gi]),
                .a(f_a[32*gi +: 32]), .b(f_b[32*gi +: 32]), .c(f_c[32*gi +: 32]),
                .out_valid(f_ov[gi]), .y(f_y[32*gi +: 32]));
            SPU_FP32_ToF16 u_tof16 (
                .clk(clk), .resetn(ures_n), .ce(1'b1), .in_valid(tf_v[gi]),
                .a(tf_a[32*gi +: 32]), .out_valid(tf_ov[gi]), .y(tf_y[16*gi +: 16]));
            SPU_F16_ToF32 u_f16 (
                .clk(clk), .resetn(ures_n), .ce(1'b1), .in_valid(hf_v[gi]),
                .h(hf_h[16*gi +: 16]), .out_valid(hf_ov[gi]), .y(hf_y[32*gi +: 32]));
        end
    endgenerate

    SPU_Expf u_expf (
        .clk(clk), .resetn(ures_n), .ce(1'b1), .in_valid(ex_v), .x(ex_x),
        .out_valid(ex_ov), .y(ex_y));

    // Accumulator: operand = 0 on the first element of a row, else the
    // previous partial sum of that row (straight from the output when it
    // leaves the unit in this cycle, else from acch_r).
    wire [63:0] acc_prev = (acc_ov && (acc_os == acc_s_r)) ? acc_y : acch_r[acc_s_r[1:0]];
    wire [63:0] acc_op   = acc_first_r ? 64'd0 : acc_prev;
    SPU_FP64_AccF32 u_acc (
        .clk(clk), .resetn(ures_n), .ce(1'b1), .in_valid(acc_v_r),
        .acc(acc_op), .x(acc_x_r), .out_valid(acc_ov), .y(acc_y));
    SPU_FP_Delay #(.W(6), .D(AL)) u_acc_tag (
        .clk(clk), .ce(1'b1), .d({acc_s_r, acc_last_r}), .q({acc_os, acc_olast}));

    // Iterative units (RMS tail, softmax reciprocal)
    reg         dv_start, sq_start, rd_start, rc_start;
    reg  [63:0] dv_a, rc_a;
    reg  [31:0] sq_a, rd_b;
    wire        dv_done, sq_done, rd_done, rc_done;
    wire [31:0] dv_y, sq_y, rd_y, rc_y;
    SPU_FP64_DivToF32 u_dv (.clk(clk), .resetn(ures_n), .start(dv_start),
        .a(dv_a), .b(nf64_r), .busy(), .done(dv_done), .y(dv_y));
    SPU_FP32_Sqrt u_sq (.clk(clk), .resetn(ures_n), .start(sq_start),
        .a(sq_a), .busy(), .done(sq_done), .y(sq_y));
    SPU_FP32_Div u_rd (.clk(clk), .resetn(ures_n), .start(rd_start),
        .a(F_ONE), .b(rd_b), .busy(), .done(rd_done), .y(rd_y));
    SPU_FP64_RecipToF32 u_rc (.clk(clk), .resetn(ures_n), .start(rc_start),
        .a(rc_a), .busy(), .done(rc_done), .y(rc_y));

    // ------------------------------------------------------------------
    // RMS pass 1: x*x -> accumulator (consumer stage D + 1 + ML)
    // ------------------------------------------------------------------
    wire       r1p_v;
    wire [4:0] r1p_s;
    wire       r1p_first, r1p_last;
    SPU_Ctl_VDelay #(.W(1), .D(1+ML)) u_r1p_v (.clk(clk), .resetn(ures_n), .d(d_rms1), .q(r1p_v));
    SPU_FP_Delay #(.W(7), .D(1+ML)) u_r1p_t (.clk(clk), .ce(1'b1),
        .d({d_s, d_first, d_last}), .q({r1p_s, r1p_first, r1p_last}));

    // ------------------------------------------------------------------
    // RMS pass 2: stage B = D + 1 + ML (t * w), write = D + 2 + 2ML
    // INB read issued at c + 1 + ML.
    // ------------------------------------------------------------------
    wire        r2i_v;
    wire [11:0] r2i_widx;
    SPU_Ctl_VDelay #(.W(1), .D(1+ML)) u_r2i_v (.clk(clk), .resetn(ures_n),
        .d(is_v && (is_k == K_RMS2)), .q(r2i_v));
    SPU_FP_Delay #(.W(12), .D(1+ML)) u_r2i_t (.clk(clk), .ce(1'b1), .d(is_widx), .q(r2i_widx));
    wire        r2b_v;
    wire [11:0] r2b_oidx;
    SPU_Ctl_VDelay #(.W(1), .D(1+ML)) u_r2b_v (.clk(clk), .resetn(ures_n), .d(d_rms2), .q(r2b_v));
    SPU_FP_Delay #(.W(12), .D(1+ML)) u_r2b_t (.clk(clk), .ce(1'b1), .d(d_oidx), .q(r2b_oidx));
    wire        r2w_v;
    wire [11:0] r2w_oidx;
    SPU_Ctl_VDelay #(.W(1), .D(1+ML)) u_r2w_v (.clk(clk), .resetn(ures_n), .d(r2b_v), .q(r2w_v));
    SPU_FP_Delay #(.W(12), .D(1+ML)) u_r2w_t (.clk(clk), .ce(1'b1), .d(r2b_oidx), .q(r2w_oidx));

    // ------------------------------------------------------------------
    // ROPE: bundle of {x0 word, x1 word, rope pair words}; half h in cycle
    // H = bundle + 1 + h; Mul at H+1, FMA operand at H+1+ML, write at
    // H+2+ML+FL.
    // ------------------------------------------------------------------
    reg  [127:0] rp_x0w, rp_r0w;
    reg  [127:0] b_x0, b_x1, b_r0, b_r1;
    reg  [11:0]  b_lo, b_hi;
    reg          b_v0, b_v1;
    wire         rope_h_v = b_v0 | b_v1;
    wire         rope_half = b_v1;
    wire [127:0] b_rs = b_v1 ? b_r1 : b_r0;
    reg          rh_v;               // operand stage done (cycle H+1)
    reg          rh_half;
    reg  [11:0]  rh_lo, rh_hi;
    reg  [255:0] rh_raw;             // {s1,c1,x1_1,x0_1, s0,c0,x1_0,x0_0}
    wire         rf_v;
    wire         rf_half;
    wire [11:0]  rf_lo, rf_hi;
    wire [255:0] rf_raw;
    SPU_Ctl_VDelay #(.W(1), .D(ML)) u_rf_v (.clk(clk), .resetn(ures_n), .d(rh_v), .q(rf_v));
    SPU_FP_Delay #(.W(1+12+12+256), .D(ML)) u_rf_t (.clk(clk), .ce(1'b1),
        .d({rh_half, rh_lo, rh_hi, rh_raw}), .q({rf_half, rf_lo, rf_hi, rf_raw}));
    wire         rw_v;
    wire         rw_half;
    wire [11:0]  rw_lo, rw_hi;
    SPU_Ctl_VDelay #(.W(1), .D(1+FL)) u_rw_v (.clk(clk), .resetn(ures_n), .d(rf_v), .q(rw_v));
    SPU_FP_Delay #(.W(25), .D(1+FL)) u_rw_t (.clk(clk), .ce(1'b1),
        .d({rf_half, rf_lo, rf_hi}), .q({rw_half, rw_lo, rw_hi}));
    reg          ra_we_r;
    reg  [11:0]  ra_idx_r;
    reg  [15:0]  ra_be_r;
    reg  [127:0] ra_wdata_r;

    // ------------------------------------------------------------------
    // GEGLU: D: a word; ToF16 in D+1; GELU read at D+1+TL; data at
    // GD = D+1+TL+M; F16 operand at GD -> f at X = GD+1+HL; Mul operand at
    // X; write at X+1+ML.  INB read issued at X - M.
    // ------------------------------------------------------------------
    localparam integer GEG_X = 1 + TL + M + 1 + HL;   // X - D
    reg  [127:0] g_a_r;
    reg  [3:0]   g_le_r, g_ge_r;
    reg  [11:0]  g_oidx_r;
    reg          g_v_r;
    wire         gh_v = tf_ov[0];
    wire [3:0]   gsel_v;
    wire [4*3-1:0] gsel;
    SPU_Ctl_VDelay #(.W(1), .D(M)) u_gsel_v (.clk(clk), .resetn(ures_n), .d(gh_v), .q(gsel_v[0]));
    assign gsel_v[3:1] = 3'd0;
    SPU_FP_Delay #(.W(12), .D(M)) u_gsel (.clk(clk), .ce(1'b1),
        .d({tf_y[48 +: 3], tf_y[32 +: 3], tf_y[16 +: 3], tf_y[0 +: 3]}), .q(gsel));
    wire         gx_v;
    wire [127:0] gx_a;
    wire [3:0]   gx_le, gx_ge;
    wire [11:0]  gx_oidx;
    SPU_Ctl_VDelay #(.W(1), .D(GEG_X-1)) u_gx_v (.clk(clk), .resetn(ures_n), .d(g_v_r), .q(gx_v));
    SPU_FP_Delay #(.W(128+8+12), .D(GEG_X-1)) u_gx_t (.clk(clk), .ce(1'b1),
        .d({g_a_r, g_le_r, g_ge_r, g_oidx_r}), .q({gx_a, gx_le, gx_ge, gx_oidx}));
    wire         gi_v;
    wire [11:0]  gi_widx;
    SPU_Ctl_VDelay #(.W(1), .D(GEG_X)) u_gi_v (.clk(clk), .resetn(ures_n),
        .d(is_v && (is_k == K_GEG)), .q(gi_v));
    SPU_FP_Delay #(.W(12), .D(GEG_X)) u_gi_t (.clk(clk), .ce(1'b1), .d(is_widx), .q(gi_widx));
    wire         gw_v;
    wire [3:0]   gw_le;
    wire [11:0]  gw_oidx;
    SPU_Ctl_VDelay #(.W(1), .D(1+ML)) u_gw_v (.clk(clk), .resetn(ures_n), .d(gx_v), .q(gw_v));
    SPU_FP_Delay #(.W(16), .D(1+ML)) u_gw_t (.clk(clk), .ce(1'b1),
        .d({gx_le, gx_oidx}), .q({gw_le, gw_oidx}));

    // ------------------------------------------------------------------
    // SOFTMAX pass 1: E = D + 1 + ML (w), R1..R4 max reduction
    // ------------------------------------------------------------------
    wire        s1e_v;
    wire [4:0]  s1e_s;
    wire        s1e_first, s1e_last;
    wire [3:0]  s1e_m;
    SPU_Ctl_VDelay #(.W(1), .D(1+ML)) u_s1e_v (.clk(clk), .resetn(ures_n), .d(d_sm1), .q(s1e_v));
    SPU_FP_Delay #(.W(11), .D(1+ML)) u_s1e_t (.clk(clk), .ce(1'b1),
        .d({d_s, d_first, d_last, mask4}), .q({s1e_s, s1e_first, s1e_last, s1e_m}));
    reg         x1_v, x2_v, x3_v;
    reg  [4:0]  x1_s, x2_s, x3_s;
    reg         x1_f, x2_f, x3_f, x1_l, x2_l, x3_l;
    reg  [127:0] x1_w;
    reg  [31:0] x2_a, x2_b;
    reg         x2_ea, x2_eb;
    reg  [31:0] x3_c;
    reg         x3_e;
    reg  [31:0] mx_r;
    reg         mx_e;
    wire [32:0] x2_ab = f_cmb(x1_w[31:0], f_isnan(x1_w[31:0]), x1_w[63:32], f_isnan(x1_w[63:32]));
    wire [32:0] x2_cd = f_cmb(x1_w[95:64], f_isnan(x1_w[95:64]), x1_w[127:96], f_isnan(x1_w[127:96]));
    wire [32:0] x3_n  = f_cmb(x2_a, x2_ea, x2_b, x2_eb);
    wire [32:0] x4_n  = x3_f ? {x3_e, x3_c} : f_cmb(mx_r, mx_e, x3_c, x3_e);

    // ------------------------------------------------------------------
    // SOFTMAX pass 2: E (w), F3 d = w - max, Q = E+1+FL expf operand,
    // V = Q + 1 + XL expf out, lanes collected, F0/F1/F2 group sum, acc.
    // ------------------------------------------------------------------
    wire        s2e_v;
    wire [4:0]  s2e_s;
    wire [1:0]  s2e_lane;
    wire        s2e_first, s2e_last, s2e_m;
    wire [11:0] s2e_oidx;
    SPU_Ctl_VDelay #(.W(1), .D(1+ML)) u_s2e_v (.clk(clk), .resetn(ures_n), .d(d_sm2), .q(s2e_v));
    SPU_FP_Delay #(.W(5+2+3+12), .D(1+ML)) u_s2e_t (.clk(clk), .ce(1'b1),
        .d({d_s, d_lane, d_first, d_last, mbit, d_oidx}),
        .q({s2e_s, s2e_lane, s2e_first, s2e_last, s2e_m, s2e_oidx}));
    wire        s2q_v;
    SPU_Ctl_VDelay #(.W(1), .D(1+FL)) u_s2q_v (.clk(clk), .resetn(ures_n), .d(s2e_v), .q(s2q_v));
    wire        s2v_v;
    wire [4:0]  s2v_s;
    wire [1:0]  s2v_lane;
    wire        s2v_first, s2v_last;
    wire [11:0] s2v_oidx;
    SPU_Ctl_VDelay #(.W(1), .D(2+FL+XL)) u_s2v_v (.clk(clk), .resetn(ures_n), .d(s2e_v), .q(s2v_v));
    SPU_FP_Delay #(.W(5+2+2+12), .D(2+FL+XL)) u_s2v_t (.clk(clk), .ce(1'b1),
        .d({s2e_s, s2e_lane, s2e_first, s2e_last, s2e_oidx}),
        .q({s2v_s, s2v_lane, s2v_first, s2v_last, s2v_oidx}));
    reg  [31:0] cv0, cv1, cv2;
    wire        s2g3 = s2v_v && (s2v_lane == 2'd3);
    wire        s2f2_v;
    wire [4:0]  s2f2_s;
    wire        s2f2_first, s2f2_last;
    SPU_Ctl_VDelay #(.W(1), .D(1+FL)) u_s2f2_v (.clk(clk), .resetn(ures_n), .d(s2g3), .q(s2f2_v));
    SPU_FP_Delay #(.W(7), .D(1+FL)) u_s2f2_t (.clk(clk), .ce(1'b1),
        .d({s2v_s, s2v_first, s2v_last}), .q({s2f2_s, s2f2_first, s2f2_last}));
    wire [31:0] s01_d2;
    SPU_FP_Delay #(.W(32), .D(2)) u_s01 (.clk(clk), .ce(1'b1), .d(f_y[31:0]), .q(s01_d2));
    wire        s2a_v;
    wire [4:0]  s2a_s;
    wire        s2a_first, s2a_last;
    SPU_Ctl_VDelay #(.W(1), .D(1+FL)) u_s2a_v (.clk(clk), .resetn(ures_n), .d(s2f2_v), .q(s2a_v));
    SPU_FP_Delay #(.W(7), .D(1+FL)) u_s2a_t (.clk(clk), .ce(1'b1),
        .d({s2f2_s, s2f2_first, s2f2_last}), .q({s2a_s, s2a_first, s2a_last}));

    // ------------------------------------------------------------------
    // SOFTMAX pass 3: write at D + 1 + ML
    // ------------------------------------------------------------------
    wire        s3w_v;
    wire [11:0] s3w_oidx;
    SPU_Ctl_VDelay #(.W(1), .D(1+ML)) u_s3w_v (.clk(clk), .resetn(ures_n), .d(d_sm3), .q(s3w_v));
    SPU_FP_Delay #(.W(12), .D(1+ML)) u_s3w_t (.clk(clk), .ce(1'b1), .d(d_oidx), .q(s3w_oidx));

    // ------------------------------------------------------------------
    // Memory port outputs
    // ------------------------------------------------------------------
    assign inb_en  = r2i_v | gi_v;
    assign inb_idx = r2i_v ? r2i_widx : gi_widx;
    assign outa_en    = sm3_rd_r | ra_we_r;
    assign outa_we    = ra_we_r;
    assign outa_idx   = ra_we_r ? ra_idx_r : sm3_idx_r;
    assign outa_be    = ra_be_r;
    assign outa_wdata = ra_wdata_r;
    assign gelu_en  = {4{gh_v}};
    assign gelu_idx = {tf_y[63:51], tf_y[47:35], tf_y[31:19], tf_y[15:3]};

    // ------------------------------------------------------------------
    // Datapath registers (operand stages, collectors, writes)
    // ------------------------------------------------------------------
    integer li;
    always @(posedge clk) begin
        // defaults: nothing enters a unit
        m_v  <= 8'd0;
        f_v  <= 4'd0;
        tf_v <= 4'd0;
        hf_v <= 4'd0;
        ex_v <= 1'b0;
        acc_v_r <= 1'b0;
        g_v_r <= 1'b0;
        b_v0 <= 1'b0;
        b_v1 <= b_v0;
        rh_v <= 1'b0;
        ra_we_r <= 1'b0;
        outb_we <= 1'b0;

        // ---------------- stage D consumers ----------------
        if (d_rms1) begin
            m_v[0] <= 1'b1;
            m_a[31:0] <= in_lane;
            m_b[31:0] <= in_lane;
        end
        if (d_rms2) begin
            m_v[3:0] <= 4'hF;
            m_a[127:0] <= in_d;
            m_b[127:0] <= {4{scales_r[d_s]}};
        end
        if (d_sm1) begin
            m_v[3:0] <= 4'hF;
            m_a[127:0] <= in_d;
            m_b[127:0] <= {4{scale_r}};
        end
        if (d_sm2) begin
            m_v[0] <= 1'b1;
            m_a[31:0] <= in_lane;
            m_b[31:0] <= scale_r;
        end
        if (d_sm3) begin
            m_v[3:0] <= 4'hF;
            m_a[127:0] <= outa_data;
            m_b[127:0] <= {4{invs_r[d_s[1:0]]}};
        end
        if (d_rope) begin
            if (!d_phase) begin
                rp_x0w <= in_d;
                rp_r0w <= rope_data;
            end else begin
                b_x0 <= rp_x0w;
                b_x1 <= in_d;
                b_r0 <= rp_r0w;
                b_r1 <= rope_data;
                b_lo <= d_oidx;
                b_hi <= d_oidx2;
                b_v0 <= 1'b1;
            end
        end
        if (d_geg) begin
            tf_v <= 4'hF;
            tf_a <= in_d;
            g_v_r <= 1'b1;
            g_a_r <= in_d;
            g_oidx_r <= d_oidx;
            for (li = 0; li < 4; li = li + 1) begin
                g_le_r[li] <= in_d[32*li+31] && !f_isnan(in_d[32*li +: 32]) &&
                              (in_d[32*li +: 31] >= 31'h4120_0000);
                g_ge_r[li] <= !in_d[32*li+31] && !f_isnan(in_d[32*li +: 32]) &&
                              (in_d[32*li +: 31] >= 31'h4120_0000);
            end
        end

        // ---------------- RMS ----------------
        if (r1p_v) begin
            acc_v_r     <= 1'b1;
            acc_x_r     <= m_y[31:0];
            acc_s_r     <= r1p_s;
            acc_first_r <= r1p_first;
            acc_last_r  <= r1p_last;
        end
        if (r2b_v) begin
            m_v[7:4] <= 4'hF;
            m_a[255:128] <= m_y[127:0];
            m_b[255:128] <= inb_data;
        end
        if (r2w_v) begin
            outb_we <= 1'b1;
            outb_idx <= r2w_oidx;
            outb_be <= 16'hFFFF;
            outb_wdata <= m_y[255:128];
        end

        // ---------------- ROPE ----------------
        if (rope_h_v) begin
            rh_v <= 1'b1;
            rh_half <= rope_half;
            rh_lo <= b_lo;
            rh_hi <= b_hi;
            for (li = 0; li < 2; li = li + 1) begin
                // pair li of this half: lane 2*half + li
                m_v[4*li +: 4] <= 4'hF;
                m_a[32*(4*li+0) +: 32] <= b_x0[32*(2*rope_half+li) +: 32];
                m_b[32*(4*li+0) +: 32] <= b_rs[64*li +: 32];
                m_a[32*(4*li+1) +: 32] <= b_x1[32*(2*rope_half+li) +: 32];
                m_b[32*(4*li+1) +: 32] <= b_rs[64*li+32 +: 32];
                m_a[32*(4*li+2) +: 32] <= b_x0[32*(2*rope_half+li) +: 32];
                m_b[32*(4*li+2) +: 32] <= b_rs[64*li+32 +: 32];
                m_a[32*(4*li+3) +: 32] <= b_x1[32*(2*rope_half+li) +: 32];
                m_b[32*(4*li+3) +: 32] <= b_rs[64*li +: 32];
                rh_raw[128*li +: 128] <= {b_rs[64*li+32 +: 32],
                                          b_rs[64*li +: 32],
                                          b_x1[32*(2*rope_half+li) +: 32],
                                          b_x0[32*(2*rope_half+li) +: 32]};
            end
        end
        if (rf_v) begin
            f_v <= 4'hF;
            for (li = 0; li < 2; li = li + 1) begin
                // products: x0c = m_y[4li], x1s = [4li+1], x0s = [4li+2], x1c = [4li+3]
                // raw: x0 = [0], x1 = [1], c = [2], s = [3] of rf_raw[128li]
                case (form_r)
                    2'd0: begin
                        f_a[32*(2*li) +: 32] <= m_y[32*(4*li+0) +: 32];
                        f_b[32*(2*li) +: 32] <= F_ONE;
                        f_c[32*(2*li) +: 32] <= f_neg(m_y[32*(4*li+1) +: 32]);
                        f_a[32*(2*li+1) +: 32] <= m_y[32*(4*li+2) +: 32];
                        f_b[32*(2*li+1) +: 32] <= F_ONE;
                        f_c[32*(2*li+1) +: 32] <= m_y[32*(4*li+3) +: 32];
                    end
                    2'd1: begin
                        f_a[32*(2*li) +: 32] <= rf_raw[128*li +: 32];
                        f_b[32*(2*li) +: 32] <= rf_raw[128*li+64 +: 32];
                        f_c[32*(2*li) +: 32] <= f_neg(m_y[32*(4*li+1) +: 32]);
                        f_a[32*(2*li+1) +: 32] <= rf_raw[128*li +: 32];
                        f_b[32*(2*li+1) +: 32] <= rf_raw[128*li+96 +: 32];
                        f_c[32*(2*li+1) +: 32] <= m_y[32*(4*li+3) +: 32];
                    end
                    default: begin
                        f_a[32*(2*li) +: 32] <= f_neg(rf_raw[128*li+32 +: 32]);
                        f_b[32*(2*li) +: 32] <= rf_raw[128*li+96 +: 32];
                        f_c[32*(2*li) +: 32] <= m_y[32*(4*li+0) +: 32];
                        f_a[32*(2*li+1) +: 32] <= rf_raw[128*li+32 +: 32];
                        f_b[32*(2*li+1) +: 32] <= rf_raw[128*li+64 +: 32];
                        f_c[32*(2*li+1) +: 32] <= m_y[32*(4*li+2) +: 32];
                    end
                endcase
            end
        end
        if (rw_v) begin
            // FMA lane 2p = y[i] (lo word), 2p+1 = y[i+h] (hi word)
            outb_we <= 1'b1;
            outb_idx <= rw_lo;
            outb_be <= rw_half ? 16'hFF00 : 16'h00FF;
            outb_wdata <= rw_half ? {f_y[95:64], f_y[31:0], 64'd0}
                                  : {64'd0, f_y[95:64], f_y[31:0]};
            ra_we_r <= 1'b1;
            ra_idx_r <= rw_hi;
            ra_be_r <= rw_half ? 16'hFF00 : 16'h00FF;
            ra_wdata_r <= rw_half ? {f_y[127:96], f_y[63:32], 64'd0}
                                  : {64'd0, f_y[127:96], f_y[63:32]};
        end

        // ---------------- GEGLU ----------------
        if (gsel_v[0]) begin
            hf_v <= 4'hF;
            for (li = 0; li < 4; li = li + 1)
                hf_h[16*li +: 16] <= gelu_data[128*li + 16*gsel[3*li +: 3] +: 16];
        end
        if (gx_v) begin
            m_v[3:0] <= 4'hF;
            for (li = 0; li < 4; li = li + 1) begin
                m_a[32*li +: 32] <= gx_ge[li] ? gx_a[32*li +: 32] : hf_y[32*li +: 32];
                m_b[32*li +: 32] <= inb_data[32*li +: 32];
            end
        end
        if (gw_v) begin
            outb_we <= 1'b1;
            outb_idx <= gw_oidx;
            outb_be <= 16'hFFFF;
            for (li = 0; li < 4; li = li + 1)
                outb_wdata[32*li +: 32] <= gw_le[li] ? 32'd0 : m_y[32*li +: 32];
        end

        // ---------------- SOFTMAX pass 1 ----------------
        x1_v <= s1e_v;
        x1_s <= s1e_s; x1_f <= s1e_first; x1_l <= s1e_last;
        for (li = 0; li < 4; li = li + 1)
            x1_w[32*li +: 32] <= f_mask(m_y[32*li +: 32], mask_en_r, s1e_m[li]);
        x2_v <= x1_v;
        x2_s <= x1_s; x2_f <= x1_f; x2_l <= x1_l;
        {x2_ea, x2_a} <= x2_ab;
        {x2_eb, x2_b} <= x2_cd;
        x3_v <= x2_v;
        x3_s <= x2_s; x3_f <= x2_f; x3_l <= x2_l;
        {x3_e, x3_c} <= x3_n;
        if (x3_v)
            {mx_e, mx_r} <= x4_n;

        // ---------------- SOFTMAX pass 2 ----------------
        if (s2e_v) begin
            f_v[3] <= 1'b1;
            f_a[127:96] <= f_mask(m_y[31:0], mask_en_r, s2e_m);
            f_b[127:96] <= F_ONE;
            f_c[127:96] <= f_neg(maxs_r[s2e_s[1:0]]);
        end
        if (s2q_v) begin
            ex_v <= 1'b1;
            ex_x <= f_y[127:96];
        end
        if (s2v_v) begin
            case (s2v_lane)
                2'd0: cv0 <= ex_y;
                2'd1: begin
                    cv1 <= ex_y;
                    f_v[0] <= 1'b1;
                    f_a[31:0] <= cv0;
                    f_b[31:0] <= F_ONE;
                    f_c[31:0] <= ex_y;
                end
                2'd2: cv2 <= ex_y;
                default: begin
                    f_v[1] <= 1'b1;
                    f_a[63:32] <= cv2;
                    f_b[63:32] <= F_ONE;
                    f_c[63:32] <= ex_y;
                    outb_we <= 1'b1;
                    outb_idx <= s2v_oidx;
                    outb_be <= 16'hFFFF;
                    outb_wdata <= {ex_y, cv2, cv1, cv0};
                end
            endcase
        end
        if (s2f2_v) begin
            f_v[2] <= 1'b1;
            f_a[95:64] <= s01_d2;
            f_b[95:64] <= F_ONE;
            f_c[95:64] <= f_y[63:32];
        end
        if (s2a_v) begin
            acc_v_r     <= 1'b1;
            acc_x_r     <= f_y[95:64];
            acc_s_r     <= s2a_s;
            acc_first_r <= s2a_first;
            acc_last_r  <= s2a_last;
        end

        // ---------------- SOFTMAX pass 3 ----------------
        if (s3w_v) begin
            outb_we <= 1'b1;
            outb_idx <= s3w_oidx;
            outb_be <= 16'hFFFF;
            outb_wdata <= m_y[127:0];
        end

        // RMS tail: s = f32(mean + eps) on F0 (exclusive with ROPE/SOFTMAX)
        if (state_r == S_T2) begin
            f_v[0] <= 1'b1;
            f_a[31:0] <= mean_r;
            f_b[31:0] <= F_ONE;
            f_c[31:0] <= eps_r;
        end

        // accumulator partial sums per row
        if (acc_ov)
            acch_r[acc_os[1:0]] <= acc_y;
    end

    // ------------------------------------------------------------------
    // Control FSM
    // ------------------------------------------------------------------
    wire [15:0] hq = {3'd0, n_r[15:3]};
    // rows per mode: ROPE AUX1[15:0], GEGLU 1, RMS / SOFTMAX AUX1
    wire [31:0] rows_w = (mode_r == MODE_ROPE) ? {16'd0, aux1_r[15:0]} :
                         (mode_r == MODE_GEG)  ? 32'd1 : aux1_r;          // n / 8 words per half row
    wire        wr_evt = outb_we;                // one event per written word / rope half

    // f64(n), n in [4, 16384]
    function [63:0] to_f64;
        input [15:0] v;
        integer e, b;
        reg [51:0] fr;
        begin
            e = 0;
            for (b = 0; b < 16; b = b + 1)
                if (v[b]) e = b;
            fr = ({36'd0, v} << (52 - e));
            to_f64 = {1'b0, 11'd1023 + e[10:0], fr[51:0]};
        end
    endfunction

    integer ai;
    always @(posedge clk) begin
        if (!resetn) begin
            state_r <= S_IDLE;
            busy_r <= 1'b0;
            done <= 1'b0;
            error <= 1'b0;
            error_code <= ERR_NONE;
            is_v <= 1'b0;
            mem_en <= 1'b0;
            rope_en <= 1'b0;
            mask_en <= 1'b0;
            sm3_rd_r <= 1'b0;
            dv_start <= 1'b0; sq_start <= 1'b0; rd_start <= 1'b0; rc_start <= 1'b0;
            wr_cnt_r <= 16'd0;
            sum_cnt_r <= 5'd0;
            max_cnt_r <= 5'd0;
        end else begin
            is_v <= 1'b0;
            mem_en <= 1'b0;
            rope_en <= 1'b0;
            mask_en <= 1'b0;
            sm3_rd_r <= 1'b0;
            dv_start <= 1'b0; sq_start <= 1'b0; rd_start <= 1'b0; rc_start <= 1'b0;
            is_first <= 1'b0;
            is_last <= 1'b0;

            if (wr_evt)
                wr_cnt_r <= wr_cnt_r + 16'd1;
            if (acc_ov && acc_olast) begin
                sums_r[acc_os] <= acc_y;
                sum_cnt_r <= sum_cnt_r + 5'd1;
            end
            if (x3_v && x3_l) begin
                maxs_r[x3_s[1:0]] <= x4_n[32] ? F_NEGINF : x4_n[31:0];
                max_cnt_r <= max_cnt_r + 5'd1;
            end

            if (soft_reset) begin
                state_r <= S_IDLE;
                busy_r <= 1'b0;
                done <= 1'b0;
                error <= 1'b0;
                error_code <= ERR_NONE;
            end else begin
                if (clear_done && (state_r == S_DONE || state_r == S_ERROR || state_r == S_IDLE)) begin
                    done <= 1'b0;
                    error <= 1'b0;
                    error_code <= ERR_NONE;
                    if (state_r != S_IDLE)
                        state_r <= S_IDLE;
                end

                case (state_r)
                    S_IDLE, S_DONE, S_ERROR: begin
                        if (start) begin
                            mode_r <= mode;
                            len_r  <= len;
                            aux0_r <= aux0;
                            aux1_r <= aux1;
                            aux2_r <= aux2;
                            lock_r <= stream_locked;
                            done <= 1'b0;
                            error <= 1'b0;
                            error_code <= ERR_NONE;
                            busy_r <= 1'b1;
                            state_r <= S_CHK1;
                        end
                    end

                    S_CHK1: begin
                        // rows per mode
                        rows_r <= (rows_w > 32'd16384) ? 16'hFFFF : rows_w[15:0];
                        big_r  <= (len_r > 32'd16384) || (rows_w > 32'd16384);
                        prod_r <= len_r[14:0] * rows_w[14:0];
                        n_r    <= len_r[15:0];
                        wpr_r  <= len_r[14:2];
                        nf64_r <= to_f64(len_r[15:0]);
                        eps_r  <= aux0_r;
                        scale_r <= aux0_r;
                        set_r  <= aux0_r[0];
                        form_r <= aux1_r[17:16];
                        mask_en_r <= aux2_r[0];
                        state_r <= S_CHK2;
                    end

                    S_CHK2: begin
                        // common initialisation of the first group
                        r0_r <= 16'd0;
                        gbase_r <= 16'd0;
                        base_r <= 16'd0;
                        s_r <= 5'd0;
                        k_r <= 16'd0;
                        lane_r <= 2'd0;
                        t_r <= 6'd0;
                        ph_r <= 1'b0;
                        ts_r <= 5'd0;
                        wr_cnt_r <= wr_evt ? 16'd1 : 16'd0;
                        sum_cnt_r <= 5'd0;
                        max_cnt_r <= 5'd0;
                        if (lock_r) begin
                            error <= 1'b1; error_code <= ERR_STREAM_BUSY;
                            done <= 1'b1; busy_r <= 1'b0; state_r <= S_ERROR;
                        end else if ((mode_r < MODE_RMS) || (mode_r > MODE_GEG) ||
                                     ((mode_r == MODE_ROPE) && (form_r == 2'd3))) begin
                            error <= 1'b1; error_code <= ERR_BAD_MODE;
                            done <= 1'b1; busy_r <= 1'b0; state_r <= S_ERROR;
                        end else if ((len_r == 32'd0) || (len_r[1:0] != 2'd0) ||
                                     ((mode_r == MODE_ROPE) &&
                                      ((len_r[2:0] != 3'd0) || (len_r > 32'd256)))) begin
                            error <= 1'b1; error_code <= ERR_BAD_LENGTH;
                            done <= 1'b1; busy_r <= 1'b0; state_r <= S_ERROR;
                        end else if ((rows_r == 16'd0) || big_r || (prod_r > 30'd16384)) begin
                            error <= 1'b1; error_code <= ERR_RANGE;
                            done <= 1'b1; busy_r <= 1'b0; state_r <= S_ERROR;
                        end else begin
                            // expected write events: rows*n/4 (x2 for softmax)
                            exp_wr_r <= (mode_r == MODE_SM) ? {prod_r[15:2], 1'b0}
                                                            : {2'd0, prod_r[15:2]};
                            case (mode_r)
                                MODE_RMS: begin
                                    g_r <= (rows_r > RMS_G) ? RMS_G[4:0] : rows_r[4:0];
                                    state_r <= S_R1;
                                end
                                MODE_ROPE: state_r <= S_P;
                                MODE_SM: begin
                                    g_r <= (rows_r > SM_G) ? SM_G[4:0] : rows_r[4:0];
                                    state_r <= S_S1;
                                end
                                default: state_r <= S_G;
                            endcase
                        end
                    end

                    // ============ RMS pass 1: interleaved f64 sums ============
                    S_R1: begin
                        if (s_r < g_r) begin
                            is_v <= 1'b1;
                            is_k <= K_RMS1;
                            is_s <= s_r;
                            is_lane <= k_r[1:0];
                            is_first <= (k_r == 16'd0);
                            is_last <= (k_r == n_r - 16'd1);
                            mem_en <= 1'b1;
                            mem_index <= {16'd0, base_r + {2'd0, k_r[15:2]}};
                        end
                        if (s_r == RMS_G - 1) begin
                            s_r <= 5'd0;
                            base_r <= gbase_r;
                            if (k_r == n_r - 16'd1) begin
                                k_r <= 16'd0;
                                state_r <= S_R1W;
                            end else begin
                                k_r <= k_r + 16'd1;
                            end
                        end else begin
                            s_r <= s_r + 5'd1;
                            base_r <= base_r + {3'd0, wpr_r};
                        end
                    end
                    S_R1W: begin
                        if (sum_cnt_r == g_r) begin
                            sum_cnt_r <= (acc_ov && acc_olast) ? 5'd1 : 5'd0;
                            ts_r <= 5'd0;
                            state_r <= S_T0;
                        end
                    end
                    // tail per row: mean, +eps, sqrt, 1/r
                    S_T0: begin
                        dv_start <= 1'b1;
                        dv_a <= sums_r[ts_r];
                        state_r <= S_T1;
                    end
                    S_T1: if (dv_done) begin
                        mean_r <= dv_y;
                        state_r <= S_T2;
                    end
                    S_T2: begin
                        state_r <= S_T3;
                    end
                    S_T3: if (f_ov[0]) begin
                        sv_r <= f_y[31:0];
                        state_r <= S_T4;
                    end
                    S_T4: begin
                        sq_start <= 1'b1;
                        sq_a <= sv_r;
                        state_r <= S_T5;
                    end
                    S_T5: if (sq_done) begin
                        rt_r <= sq_y;
                        state_r <= S_T6;
                    end
                    S_T6: begin
                        rd_start <= 1'b1;
                        rd_b <= rt_r;
                        state_r <= S_T7;
                    end
                    S_T7: if (rd_done) begin
                        scales_r[ts_r] <= rd_y;
                        if (ts_r == g_r - 5'd1) begin
                            ts_r <= 5'd0;
                            s_r <= 5'd0;
                            k_r <= 16'd0;
                            base_r <= gbase_r;
                            state_r <= S_R2;
                        end else begin
                            ts_r <= ts_r + 5'd1;
                            state_r <= S_T0;
                        end
                    end
                    // ============ RMS pass 2: y = (x*scale)*w ============
                    S_R2: begin
                        is_v <= 1'b1;
                        is_k <= K_RMS2;
                        is_s <= s_r;
                        is_oidx <= base_r[11:0] + k_r[11:0];
                        is_widx <= k_r[11:0];
                        mem_en <= 1'b1;
                        mem_index <= {16'd0, base_r + k_r};
                        if (k_r == {3'd0, wpr_r} - 16'd1) begin
                            k_r <= 16'd0;
                            base_r <= base_r + {3'd0, wpr_r};
                            if (s_r == g_r - 5'd1) begin
                                s_r <= 5'd0;
                                r0_r <= r0_r + {11'd0, g_r};
                                gbase_r <= base_r + {3'd0, wpr_r};
                                if (r0_r + {11'd0, g_r} == rows_r) begin
                                    state_r <= S_DRAIN;
                                end else begin
                                    state_r <= S_R1;
                                end
                            end else begin
                                s_r <= s_r + 5'd1;
                            end
                        end else begin
                            k_r <= k_r + 16'd1;
                        end
                    end

                    // ============ ROPE ============
                    S_P: begin
                        is_v <= 1'b1;
                        is_k <= K_ROPE;
                        is_phase <= ph_r;
                        is_oidx  <= base_r[11:0] + k_r[11:0];
                        is_oidx2 <= base_r[11:0] + hq[11:0] + k_r[11:0];
                        mem_en <= 1'b1;
                        mem_index <= {16'd0, base_r + (ph_r ? hq : 16'd0) + k_r};
                        rope_en <= 1'b1;
                        rope_idx <= {set_r, k_r[4:0], ph_r};
                        ph_r <= !ph_r;
                        if (ph_r) begin
                            if (k_r == hq - 16'd1) begin
                                k_r <= 16'd0;
                                base_r <= base_r + {3'd0, wpr_r};
                                r0_r <= r0_r + 16'd1;
                                if (r0_r == rows_r - 16'd1)
                                    state_r <= S_DRAIN;
                            end else begin
                                k_r <= k_r + 16'd1;
                            end
                        end
                    end

                    // ============ GEGLU ============
                    S_G: begin
                        is_v <= 1'b1;
                        is_k <= K_GEG;
                        is_oidx <= k_r[11:0];
                        is_widx <= k_r[11:0];
                        mem_en <= 1'b1;
                        mem_index <= {16'd0, k_r};
                        if (k_r == {3'd0, wpr_r} - 16'd1)
                            state_r <= S_DRAIN;
                        else
                            k_r <= k_r + 16'd1;
                    end

                    // ============ SOFTMAX pass 1: row max ============
                    S_S1: begin
                        is_v <= 1'b1;
                        is_k <= K_SM1;
                        is_s <= s_r;
                        is_first <= (k_r == 16'd0);
                        is_last <= (k_r == {3'd0, wpr_r} - 16'd1);
                        is_bit <= k_r[4:0];
                        mem_en <= 1'b1;
                        mem_index <= {16'd0, base_r + k_r};
                        mask_en <= 1'b1;
                        mask_idx <= k_r[11:5];
                        if (k_r == 16'd0)
                            rb_r[s_r[1:0]] <= base_r[11:0];
                        if (k_r == {3'd0, wpr_r} - 16'd1) begin
                            k_r <= 16'd0;
                            base_r <= base_r + {3'd0, wpr_r};
                            if (s_r == g_r - 5'd1) begin
                                s_r <= 5'd0;
                                t_r <= 6'd0;
                                rlen_m1_r <= ({g_r[3:0], 2'b00} > AL) ? ({g_r[3:0], 2'b00} - 6'd1)
                                                                      : (AL - 1);
                                state_r <= S_S1W;
                            end else begin
                                s_r <= s_r + 5'd1;
                            end
                        end else begin
                            k_r <= k_r + 16'd1;
                        end
                    end
                    S_S1W: begin
                        if (max_cnt_r == g_r) begin
                            max_cnt_r <= (x3_v && x3_l) ? 5'd1 : 5'd0;
                            state_r <= S_S2;
                        end
                    end
                    // ============ SOFTMAX pass 2: exp, write v, f64 sum ============
                    S_S2: begin
                        if (t_r < {g_r[3:0], 2'b00}) begin
                            is_v <= 1'b1;
                            is_k <= K_SM2;
                            is_s <= {3'd0, t_r[3:2]};
                            is_lane <= t_r[1:0];
                            is_first <= (k_r == 16'd0);
                            is_last <= (k_r == {3'd0, wpr_r} - 16'd1);
                            is_bit <= k_r[4:0];
                            is_oidx <= rb_r[t_r[3:2]] + k_r[11:0];
                            mem_en <= 1'b1;
                            mem_index <= {20'd0, rb_r[t_r[3:2]] + k_r[11:0]};
                            mask_en <= 1'b1;
                            mask_idx <= k_r[11:5];
                        end
                        if (t_r == rlen_m1_r) begin
                            t_r <= 6'd0;
                            if (k_r == {3'd0, wpr_r} - 16'd1) begin
                                k_r <= 16'd0;
                                state_r <= S_S2W;
                            end else begin
                                k_r <= k_r + 16'd1;
                            end
                        end else begin
                            t_r <= t_r + 6'd1;
                        end
                    end
                    S_S2W: begin
                        if (sum_cnt_r == g_r) begin
                            sum_cnt_r <= 5'd0;
                            ts_r <= 5'd0;
                            state_r <= S_SR0;
                        end
                    end
                    S_SR0: begin
                        rc_start <= 1'b1;
                        rc_a <= sums_r[ts_r];
                        state_r <= S_SR1;
                    end
                    S_SR1: if (rc_done) begin
                        invs_r[ts_r[1:0]] <= rc_y;
                        if (ts_r == g_r - 5'd1) begin
                            s_r <= 5'd0;
                            k_r <= 16'd0;
                            state_r <= S_S3;
                        end else begin
                            ts_r <= ts_r + 5'd1;
                            state_r <= S_SR0;
                        end
                    end
                    // ============ SOFTMAX pass 3: y = v * inv ============
                    S_S3: begin
                        is_v <= 1'b1;
                        is_k <= K_SM3;
                        is_s <= s_r;
                        is_oidx <= rb_r[s_r[1:0]] + k_r[11:0];
                        sm3_rd_r <= 1'b1;
                        sm3_idx_r <= rb_r[s_r[1:0]] + k_r[11:0];
                        if (k_r == {3'd0, wpr_r} - 16'd1) begin
                            k_r <= 16'd0;
                            if (s_r == g_r - 5'd1) begin
                                s_r <= 5'd0;
                                r0_r <= r0_r + {11'd0, g_r};
                                gbase_r <= base_r;
                                if (r0_r + {11'd0, g_r} == rows_r) begin
                                    state_r <= S_DRAIN;
                                end else begin
                                    g_r <= sm_g_next_after(rows_r, r0_r + {11'd0, g_r});
                                    state_r <= S_S1;
                                end
                            end else begin
                                s_r <= s_r + 5'd1;
                            end
                        end else begin
                            k_r <= k_r + 16'd1;
                        end
                    end

                    S_DRAIN: begin
                        if (wr_cnt_r == exp_wr_r) begin
                            done <= 1'b1;
                            busy_r <= 1'b0;
                            state_r <= S_DONE;
                        end
                    end

                    default: begin
                        state_r <= S_IDLE;
                        busy_r <= 1'b0;
                    end
                endcase

                // RMS group size for the next group (set when pass 2 ends)
                if ((state_r == S_R2) && (k_r == {3'd0, wpr_r} - 16'd1) &&
                    (s_r == g_r - 5'd1) && (r0_r + {11'd0, g_r} != rows_r))
                    g_r <= rms_g_next_after(rows_r, r0_r + {11'd0, g_r});
            end
        end
    end


    function [4:0] rms_g_next_after;
        input [15:0] rows;
        input [15:0] r0;
        rms_g_next_after = ((rows - r0) > RMS_G) ? RMS_G[4:0] : (rows[4:0] - r0[4:0]);
    endfunction
    function [4:0] sm_g_next_after;
        input [15:0] rows;
        input [15:0] r0;
        sm_g_next_after = ((rows - r0) > SM_G) ? SM_G[4:0] : (rows[4:0] - r0[4:0]);
    endfunction

endmodule
