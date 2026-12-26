`timescale 1ns / 1ps
// ============================================================================
// SPU_Expf.v - one lane of ggml_v_expf (ggml-cpu vec.h, __ARM_NEON path)
// for the KR260 FP32 SPU (TASK exp1, steps 5.B.3 and 5.C).
//
// One element per enabled cycle, fixed latency SPU_EXPF_LAT.  Built
// only from the SPU_Lib.v primitives, so every step rounds exactly like
// the NEON code:
//
//   z  = fma(x, C1, R)                  n  = z - R
//   b  = fma(-n, C3, fma(-n, C2, x))    e  = bits(z) << 23
//   k  = bits(e + bits(1.0f))           u  = b*b
//   j  = fma(fma(fma(C8,b,C7), u, fma(C6,b,C5)), u, C4*b)
//   c  = |n| > 126                      d  = (n <= 0) ? 0x82000000 : 0
//   s1 = bits(d + 0x7f000000)           s2 = bits(e - d)
//   y  = |n| > 192 ? s1*s1 : (c ? fma(s2,j,s2)*s1 : fma(k,j,k))
//
// The NEON code picks the fast path for a whole vector only when no lane has
// |n| > 126; for such a lane both paths give k + k*j, so this per-lane form
// is exact for any vector grouping.
//
// s1 is 0x01000000 (2^-125) when n <= 0 and 0x7F000000 (2^127) otherwise, so
// s1*s1 rounds to exactly +0 or +inf: it is a constant, not a multiplier.
// The schedule (cycle each value is ready) is in SPU_Lib_lat.vh.
// ============================================================================
module SPU_Expf (
    input  wire        clk,
    input  wire        resetn,
    input  wire        ce,
    input  wire        in_valid,
    input  wire [31:0] x,
    output wire        out_valid,
    output reg  [31:0] y
);
`include "SPU_Lib_lat.vh"

    localparam [31:0] C_R   = 32'h4B40_0000;   // 0x1.8p23
    localparam [31:0] C_LOG = 32'h3FB8_AA3B;   // 0x1.715476p+0
    localparam [31:0] C_LN1 = 32'h3F31_7200;   // 0x1.62e4p-1
    localparam [31:0] C_LN2 = 32'h35BF_BE8E;   // 0x1.7f7d1cp-20
    localparam [31:0] C_P1  = 32'h3F7F_FFF6;   // 0x1.ffffecp-1
    localparam [31:0] C_P2  = 32'h3EFF_FEDB;   // 0x1.fffdb6p-2
    localparam [31:0] C_P3  = 32'h3E2A_AF33;   // 0x1.555e66p-3
    localparam [31:0] C_P4  = 32'h3D2B_9F17;   // 0x1.573e2ep-5
    localparam [31:0] C_P5  = 32'h3C07_2010;   // 0x1.0e4020p-7
    localparam [31:0] F_126 = 32'h42FC_0000;
    localparam [31:0] F_192 = 32'h4340_0000;

    localparam integer LF = SPU_FP32_FMA_LAT;
    localparam integer LA = SPU_FP32_ADD_LAT;
    localparam integer LM = SPU_FP32_MUL_LAT;

    // ---------------- z = fma(x, C1, R) ----------------
    wire [31:0] z;
    SPU_FP32_FMA u_z (
        .clk(clk), .resetn(resetn), .ce(ce), .in_valid(1'b1),
        .a(x), .b(C_LOG), .c(C_R), .out_valid(), .y(z));

    // ---------------- n = z - R ----------------
    wire [31:0] n;
    SPU_FP32_Add u_n (
        .clk(clk), .resetn(resetn), .ce(ce), .in_valid(1'b1),
        .a(z), .b(C_R ^ 32'h8000_0000), .out_valid(), .y(n));

    // e = bits(z) << 23: only z[8:0] survives, delayed to T_N
    wire [8:0] e9;
    SPU_FP_Delay #(.W(9), .D(LA)) u_e (.clk(clk), .ce(ce), .d(z[8:0]), .q(e9));

    // ---------------- t = fma(-n, C2, x) ----------------
    wire [31:0] x_n;
    SPU_FP_Delay #(.W(32), .D(SPU_EXPF_T_N)) u_x (.clk(clk), .ce(ce), .d(x), .q(x_n));
    wire [31:0] t;
    SPU_FP32_FMA u_t (
        .clk(clk), .resetn(resetn), .ce(ce), .in_valid(1'b1),
        .a(n ^ 32'h8000_0000), .b(C_LN1), .c(x_n), .out_valid(), .y(t));

    // ---------------- b = fma(-n, C3, t) ----------------
    wire [31:0] n_t;
    SPU_FP_Delay #(.W(32), .D(SPU_EXPF_T_T - SPU_EXPF_T_N)) u_nd (
        .clk(clk), .ce(ce), .d(n), .q(n_t));
    wire [31:0] bb;
    SPU_FP32_FMA u_b (
        .clk(clk), .resetn(resetn), .ce(ce), .in_valid(1'b1),
        .a(n_t ^ 32'h8000_0000), .b(C_LN2), .c(t), .out_valid(), .y(bb));

    // ---------------- u, m1, p1, p2 ----------------
    wire [31:0] u, m1, p1, p2;
    SPU_FP32_Mul u_u (
        .clk(clk), .resetn(resetn), .ce(ce), .in_valid(1'b1),
        .a(bb), .b(bb), .out_valid(), .y(u));
    SPU_FP32_Mul u_m1 (
        .clk(clk), .resetn(resetn), .ce(ce), .in_valid(1'b1),
        .a(C_P1), .b(bb), .out_valid(), .y(m1));
    SPU_FP32_FMA u_p1 (
        .clk(clk), .resetn(resetn), .ce(ce), .in_valid(1'b1),
        .a(C_P3), .b(bb), .c(C_P2), .out_valid(), .y(p1));
    SPU_FP32_FMA u_p2 (
        .clk(clk), .resetn(resetn), .ce(ce), .in_valid(1'b1),
        .a(C_P5), .b(bb), .c(C_P4), .out_valid(), .y(p2));

    // ---------------- p3 = fma(p2, u, p1) ----------------
    wire [31:0] p1_d, p2_d, uu_p, uu_j, m1_j;
    SPU_FP_Delay #(.W(32), .D(SPU_EXPF_T_P3I - SPU_EXPF_T_P12)) u_p1d (
        .clk(clk), .ce(ce), .d(p1), .q(p1_d));
    SPU_FP_Delay #(.W(32), .D(SPU_EXPF_T_P3I - SPU_EXPF_T_P12)) u_p2d (
        .clk(clk), .ce(ce), .d(p2), .q(p2_d));
    SPU_FP_Delay #(.W(32), .D(SPU_EXPF_T_P3I - SPU_EXPF_T_UM)) u_ud (
        .clk(clk), .ce(ce), .d(u), .q(uu_p));
    wire [31:0] p3;
    SPU_FP32_FMA u_p3 (
        .clk(clk), .resetn(resetn), .ce(ce), .in_valid(1'b1),
        .a(p2_d), .b(uu_p), .c(p1_d), .out_valid(), .y(p3));

    // ---------------- j = fma(p3, u, C4*b) ----------------
    SPU_FP_Delay #(.W(32), .D(SPU_EXPF_T_P3 - SPU_EXPF_T_P3I)) u_ujd (
        .clk(clk), .ce(ce), .d(uu_p), .q(uu_j));
    SPU_FP_Delay #(.W(32), .D(SPU_EXPF_T_P3 - SPU_EXPF_T_UM)) u_m1d (
        .clk(clk), .ce(ce), .d(m1), .q(m1_j));
    wire [31:0] j;
    SPU_FP32_FMA u_j (
        .clk(clk), .resetn(resetn), .ce(ce), .in_valid(1'b1),
        .a(p3), .b(uu_j), .c(m1_j), .out_valid(), .y(j));

    // ---------------- range selection: T_N -> T_N+2 ----------------
    reg       x1_c, x1_big, x1_nle0;
    reg [8:0] x1_e9;
    always @(posedge clk) begin
        if (ce) begin
            x1_c    <= !((&n[30:23]) && (|n[22:0])) && (n[30:0] > F_126[30:0]);
            x1_big  <= !((&n[30:23]) && (|n[22:0])) && (n[30:0] > F_192[30:0]);
            x1_nle0 <= !((&n[30:23]) && (|n[22:0])) && (n[31] || (n[30:0] == 0));
            x1_e9   <= e9;
        end
    end

    // q = c ? bits(e - d) : bits(e + 1.0f); only bits 31:23 are non-zero
    reg [8:0] x2_q9;
    always @(posedge clk) begin
        if (ce)
            x2_q9 <= x1_c ? (x1_e9 - (x1_nle0 ? 9'h104 : 9'h000)) : (x1_e9 + 9'h07F);
    end

    wire [8:0] q9_j;
    SPU_FP_Delay #(.W(9), .D(SPU_EXPF_T_J - SPU_EXPF_T_N - 2)) u_q (
        .clk(clk), .ce(ce), .d(x2_q9), .q(q9_j));
    wire       nle0_r1;
    SPU_FP_Delay #(.W(1), .D(SPU_EXPF_T_R1 - SPU_EXPF_T_N - 1)) u_s1 (
        .clk(clk), .ce(ce), .d(x1_nle0), .q(nle0_r1));
    wire [2:0] sel_rc;
    SPU_FP_Delay #(.W(3), .D(SPU_EXPF_T_RC - SPU_EXPF_T_N - 1)) u_sel (
        .clk(clk), .ce(ce), .d({x1_big, x1_c, x1_nle0}), .q(sel_rc));

    // ---------------- r1 = fma(q, j, q) ----------------
    wire [31:0] q_j = {q9_j, 23'd0};
    wire [31:0] r1;
    SPU_FP32_FMA u_r1 (
        .clk(clk), .resetn(resetn), .ce(ce), .in_valid(1'b1),
        .a(q_j), .b(j), .c(q_j), .out_valid(), .y(r1));

    // ---------------- rc = r1 * s1 ----------------
    wire [31:0] s1_r1 = nle0_r1 ? 32'h0100_0000 : 32'h7F00_0000;
    wire [31:0] rc, r1_rc;
    SPU_FP32_Mul u_rc (
        .clk(clk), .resetn(resetn), .ce(ce), .in_valid(1'b1),
        .a(r1), .b(s1_r1), .out_valid(), .y(rc));
    SPU_FP_Delay #(.W(32), .D(LM)) u_r1d (.clk(clk), .ce(ce), .d(r1), .q(r1_rc));

    // ---------------- select ----------------
    // sel_rc = {|n| > 192, |n| > 126, n <= 0}; s1*s1 = +0 (n <= 0) or +inf
    always @(posedge clk) begin
        if (ce)
            y <= sel_rc[2] ? (sel_rc[0] ? 32'h0000_0000 : 32'h7F80_0000) :
                 (sel_rc[1] ? rc : r1_rc);
    end

    reg [SPU_EXPF_LAT-1:0] valid_sh;
    always @(posedge clk) begin
        if (!resetn)
            valid_sh <= {SPU_EXPF_LAT{1'b0}};
        else if (ce)
            valid_sh <= {valid_sh[SPU_EXPF_LAT-2:0], in_valid};
    end
    assign out_valid = valid_sh[SPU_EXPF_LAT-1];
endmodule
