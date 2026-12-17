`timescale 1ns / 1ps
// ============================================================================
// SPU_Lib.v - IEEE-754 arithmetic primitives for the KR260 FP32 SPU
// (TASK exp1, steps 5.B.2 and 5.C).
//
// Every module rounds to nearest, ties to even, takes and produces subnormals
// (no flush to zero), overflows to infinity and returns the canonical quiet
// NaN (f32 0x7FC00000, f64 0x7FF8000000000000, f16 0x7E00).  No Xilinx
// Floating-Point IP is used.  Golden model: RTL_planer/exp1_spu/golden.
//
// Pipelined modules (ce = clock enable, one operation per enabled cycle):
//   SPU_FP32_Mul        y = a*b
//   SPU_FP32_Add        y = a+b              (subtract: flip b[31])
//   SPU_FP32_FMA        y = a*b+c, one rounding
//   SPU_FP64_AccF32     y = acc + f64(x)     (f64 result)
//   SPU_FP32_ToF16      f32 -> f16
//   SPU_F16_ToF32       f16 -> f32 (exact)
// Iterative modules (start when !busy, done = one-cycle pulse, y held;
// busy falls on the edge that raises done, so a new start is accepted one
// cycle after done):
//   SPU_FP32_Div        y = a/b
//   SPU_FP32_Sqrt       y = sqrt(a)
//   SPU_FP64_DivToF32   y = f32(f64(a/b))
//   SPU_FP64_RecipToF32 y = f32(f64(1/a))
// Every latency is a localparam in SPU_Lib_lat.vh.  Latency = clock
// edges from the edge that samples in_valid/start to the edge that sets
// out_valid/done (checked by tb_SPU_Lib).
//
// Timing structure (5.C): every result goes through SPU_FP_RoundPipe, which
// splits rounding into 4 registered stages (sticky + subnormal shift amount /
// subnormal shift / RNE increment / overflow, special values and packing).
// Normalization is split into LZC (SPU_FP_LZC2, 2 stages) and the shift.
// Subnormal results of Add and FMA are produced by limiting the normalizing
// left shift ("stopper" bit in the LZC input) instead of a later right shift.
// 24x24 products use a 4-register DSP pipeline.
// Helpers: SPU_FP_LZC, SPU_FP_LZC2, SPU_FP_Delay, SPU_FP_RoundPipe,
//          SPU_FP_AddCore, SPU_FP_FMACase, SPU_FP_DivCore.
// ============================================================================

// ---------------------------------------------------------------------------
// Leading-zero count, combinational (used on 23/24-bit fields only).
// n = W when d == 0.
// ---------------------------------------------------------------------------
module SPU_FP_LZC #(
    parameter W  = 24,
    parameter CW = 5
) (
    input  wire [W-1:0]  d,
    output reg  [CW-1:0] n
);
    integer i;
    always @* begin
        n = W;
        for (i = 0; i < W; i = i + 1)
            if (d[i]) n = W - 1 - i;
    end
endmodule

// ---------------------------------------------------------------------------
// Leading-zero count, 2 pipeline stages (lz is valid 2 enabled edges after d).
// Stage 1: per 8-bit group, non-zero flag and local count.
// Stage 2: first non-zero group.  lz = W when d == 0.  CW must hold W.
// ---------------------------------------------------------------------------
module SPU_FP_LZC2 #(
    parameter W  = 76,
    parameter CW = 7
) (
    input  wire          clk,
    input  wire          ce,
    input  wire [W-1:0]  d,
    output reg  [CW-1:0] lz
);
    localparam integer NG = (W + 7) / 8;
    localparam integer WP = NG * 8;

    wire [WP-1:0] dext = d;
    wire [WP-1:0] dp   = dext << (WP - W);

    reg [NG-1:0]   nz;
    reg [3*NG-1:0] loc;
    reg [7:0]      grp;
    reg [2:0]      l;
    integer        g1, k1;
    always @(posedge clk) begin
        if (ce) begin
            for (g1 = 0; g1 < NG; g1 = g1 + 1) begin
                grp = dp[WP-1-8*g1 -: 8];
                l   = 3'd0;
                for (k1 = 0; k1 < 8; k1 = k1 + 1)
                    if (grp[k1]) l = 7 - k1;
                nz[g1]          <= |grp;
                loc[3*g1 +: 3]  <= l;
            end
        end
    end

    reg [CW-1:0] lzn;
    reg          any;
    integer      g2;
    always @* begin
        lzn = {CW{1'b0}};
        any = 1'b0;
        for (g2 = 0; g2 < NG; g2 = g2 + 1) begin
            if (nz[g2] && !any)
                lzn = lzn | ((g2 << 3) | loc[3*g2 +: 3]);
            any = any | nz[g2];
        end
        if (!any)
            lzn = W;
    end

    always @(posedge clk) begin
        if (ce)
            lz <= lzn;
    end
endmodule

// ---------------------------------------------------------------------------
// Delay line with clock enable. D = 0 is a wire.
// ---------------------------------------------------------------------------
module SPU_FP_Delay #(
    parameter W = 32,
    parameter D = 1
) (
    input  wire         clk,
    input  wire         ce,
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
                if (ce) begin
                    r[0] <= d;
                    for (i = 1; i < D; i = i + 1)
                        r[i] <= r[i-1];
                end
            end
            assign q = r[D-1];
        end
    endgenerate
endmodule

// ---------------------------------------------------------------------------
// Rounding pipeline, 4 stages (latency SPU_FP_ROUND_LAT = 4).
// Input value = (n / 2^(W-1)) * 2^(e - bias), plus sticky below n[0].
// Contract: e >= 2 requires n[W-1] = 1; e = 1 allows n[W-1] = 0 (subnormal
// already aligned); e < 1 is shifted right here (subnormal / underflow).
// n == 0 && !sticky is an exact zero and returns {zsign, 0}.
// force_en returns force_val unchanged (NaN, infinity, zero cases).
//   RP1  sticky reduce, subnormal shift amount, exponent field, overflow
//   RP2  subnormal right shift with lost-bit sticky
//   RP3  RNE increment on {exponent, fraction}
//   RP4  overflow / zero / forced value, pack (y changes only when valid)
// next_valid is high in the cycle before out_valid rises.
// ---------------------------------------------------------------------------
module SPU_FP_RoundPipe #(
    parameter W  = 28,
    parameter P  = 24,
    parameter EB = 8,
    parameter XW = 13
) (
    input  wire                 clk,
    input  wire                 resetn,
    input  wire                 ce,
    input  wire                 in_valid,
    input  wire                 sign,
    input  wire                 zsign,
    input  wire signed [XW-1:0] e,
    input  wire [W-1:0]         n,
    input  wire                 sticky,
    input  wire                 force_en,
    input  wire [EB+P-1:0]      force_val,
    output wire                 next_valid,
    output reg                  out_valid,
    output reg  [EB+P-1:0]      y
);
    localparam integer TW   = EB + P;
    localparam integer EMAX = (1 << EB) - 1;
    localparam integer RB   = $clog2(P + 2);

    // ---------------- RP1 ----------------
    wire [W:0]    npad = {n, 1'b0};
    wire          sub  = (e < 1);
    wire          big  = (e <= -P);
    wire [XW-1:0] ne   = 1 - e;

    reg          v1, sg1, zs1, f1, st1, z1, ov1;
    reg [P:0]    m1;
    reg [RB-1:0] r1;
    reg [EB-1:0] ef1;
    reg [TW-1:0] fv1;
    always @(posedge clk) begin
        if (!resetn)
            v1 <= 1'b0;
        else if (ce)
            v1 <= in_valid;
        if (ce) begin
            sg1 <= sign;
            zs1 <= zsign;
            f1  <= force_en;
            fv1 <= force_val;
            m1  <= n[W-1 -: P+1];
            st1 <= sticky | (|npad[W-P-1:0]);
            z1  <= !(|n) && !sticky;
            r1  <= !sub ? {RB{1'b0}} : (big ? (P + 1) : ne[RB-1:0]);
            ef1 <= (!sub && n[W-1]) ? e[EB-1:0] : {EB{1'b0}};
            ov1 <= (e >= EMAX);
        end
    end

    // ---------------- RP2 ----------------
    wire [P:0] ms = m1 >> r1;
    reg        lost;
    integer    i;
    always @* begin
        lost = 1'b0;
        for (i = 0; i <= P; i = i + 1)
            if (r1 > i) lost = lost | m1[i];
    end

    reg          v2, sg2, zs2, f2, g2, st2, z2, ov2;
    reg [P-1:0]  m2;
    reg [EB-1:0] ef2;
    reg [TW-1:0] fv2;
    always @(posedge clk) begin
        if (!resetn)
            v2 <= 1'b0;
        else if (ce)
            v2 <= v1;
        if (ce) begin
            sg2 <= sg1;
            zs2 <= zs1;
            f2  <= f1;
            fv2 <= fv1;
            m2  <= ms[P:1];
            g2  <= ms[0];
            st2 <= st1 | lost;
            z2  <= z1;
            ef2 <= ef1;
            ov2 <= ov1;
        end
    end

    // ---------------- RP3 ----------------
    wire inc = g2 & (st2 | m2[0]);

    reg          v3, sg3, zs3, f3, z3, ov3;
    reg [TW-2:0] s3;
    reg [TW-1:0] fv3;
    always @(posedge clk) begin
        if (!resetn)
            v3 <= 1'b0;
        else if (ce)
            v3 <= v2;
        if (ce) begin
            sg3 <= sg2;
            zs3 <= zs2;
            f3  <= f2;
            fv3 <= fv2;
            z3  <= z2;
            ov3 <= ov2;
            s3  <= {ef2, m2[P-2:0]} + {{(TW-2){1'b0}}, inc};
        end
    end

    // ---------------- RP4 ----------------
    assign next_valid = v3 & ce;
    always @(posedge clk) begin
        if (!resetn)
            out_valid <= 1'b0;
        else if (ce)
            out_valid <= v3;
        if (ce && v3) begin
            if (f3)
                y <= fv3;
            else if (z3)
                y <= {zs3, {(TW-1){1'b0}}};
            else if (ov3)
                y <= {sg3, {EB{1'b1}}, {(P-1){1'b0}}};
            else
                y <= {sg3, s3};
        end
    end
endmodule

// ---------------------------------------------------------------------------
// Pipelined IEEE adder for a generic format (P = precision incl. hidden bit,
// EB = exponent bits).  Latency SPU_FP_ADD_LAT = 7 + 4.
//   A1 unpack, magnitude compare, both exponent differences
//   A2 order operands, clamp alignment distance
//   A3 align smaller significand (sticky), decode subnormal stopper
//   A4 add / subtract           A5-A6 LZC (stopper limits it to ex)
//   A7 normalize shift          RP1-RP4 round
// ---------------------------------------------------------------------------
module SPU_FP_AddCore #(
    parameter P  = 24,
    parameter EB = 8
) (
    input  wire            clk,
    input  wire            resetn,
    input  wire            ce,
    input  wire            in_valid,
    input  wire [EB+P-1:0] a,
    input  wire [EB+P-1:0] b,
    output wire            out_valid,
    output wire [EB+P-1:0] y
);
    localparam integer TW = EB + P;
    localparam integer FW = P - 1;
    localparam integer MW = P + 3;              // hidden, fraction, 3 guard bits
    localparam integer RW = P + 4;              // carry + MW
    localparam integer XW = EB + 5;
    localparam integer DW = $clog2(MW + 1);
    localparam integer CW = $clog2(RW + 1);
    localparam [TW-1:0] QNAN = {1'b0, {EB{1'b1}}, 1'b1, {(P-2){1'b0}}};

    reg [6:0] vs;
    always @(posedge clk) begin
        if (!resetn)
            vs <= 7'd0;
        else if (ce)
            vs <= {vs[5:0], in_valid};
    end

    // ---------------- A1 ----------------
    wire          sa    = a[TW-1];
    wire          sb    = b[TW-1];
    wire [EB-1:0] ea    = a[TW-2:FW];
    wire [EB-1:0] eb    = b[TW-2:FW];
    wire          a_nan = (&ea) &&  (|a[FW-1:0]);
    wire          b_nan = (&eb) &&  (|b[FW-1:0]);
    wire          a_inf = (&ea) && !(|a[FW-1:0]);
    wire          b_inf = (&eb) && !(|b[FW-1:0]);
    wire          ha    = |ea;
    wire          hb    = |eb;
    wire [EB-1:0] ea1   = {ea[EB-1:1], ea[0] | !ha};
    wire [EB-1:0] eb1   = {eb[EB-1:1], eb[0] | !hb};

    reg          s1_sa, s1_sb, s1_big, s1_ha, s1_hb, s1_f;
    reg [FW-1:0] s1_fa, s1_fb;
    reg [EB-1:0] s1_ea, s1_eb, s1_dab, s1_dba;
    reg [TW-1:0] s1_fv;
    always @(posedge clk) begin
        if (ce) begin
            s1_sa  <= sa;
            s1_sb  <= sb;
            s1_big <= (a[TW-2:0] >= b[TW-2:0]);
            s1_ha  <= ha;
            s1_hb  <= hb;
            s1_fa  <= a[FW-1:0];
            s1_fb  <= b[FW-1:0];
            s1_ea  <= ea1;
            s1_eb  <= eb1;
            s1_dab <= ea1 - eb1;
            s1_dba <= eb1 - ea1;
            s1_f   <= a_nan | b_nan | a_inf | b_inf;
            s1_fv  <= (a_nan | b_nan | (a_inf & b_inf & (sa ^ sb))) ? QNAN :
                      {(a_inf ? sa : sb), {EB{1'b1}}, {FW{1'b0}}};
        end
    end

    // ---------------- A2 ----------------
    wire [EB-1:0] dexp = s1_big ? s1_dab : s1_dba;

    reg          s2_sx, s2_sub, s2_zs, s2_f;
    reg [EB-1:0] s2_ex;
    reg [DW-1:0] s2_dcl;
    reg [MW-1:0] s2_mx, s2_my;
    reg [TW-1:0] s2_fv;
    always @(posedge clk) begin
        if (ce) begin
            s2_sx  <= s1_big ? s1_sa : s1_sb;
            s2_sub <= s1_sa ^ s1_sb;
            s2_zs  <= s1_sa & s1_sb;
            s2_ex  <= s1_big ? s1_ea : s1_eb;
            s2_dcl <= (dexp > MW) ? MW : dexp[DW-1:0];
            s2_mx  <= s1_big ? {s1_ha, s1_fa, 3'b000} : {s1_hb, s1_fb, 3'b000};
            s2_my  <= s1_big ? {s1_hb, s1_fb, 3'b000} : {s1_ha, s1_fa, 3'b000};
            s2_f   <= s1_f;
            s2_fv  <= s1_fv;
        end
    end

    // ---------------- A3 ----------------
    wire [MW-1:0] mys = s2_my >> s2_dcl;
    reg           ylost;
    reg [RW-1:0]  stp;
    integer       i, k;
    always @* begin
        ylost = 1'b0;
        for (i = 0; i < MW; i = i + 1)
            if (s2_dcl > i) ylost = ylost | s2_my[i];
        // normalizing shift may not go past ex (result exponent >= 1)
        for (k = 0; k < RW; k = k + 1)
            stp[k] = (s2_ex == RW - 1 - k);
    end

    reg          s3_sx, s3_sub, s3_zs, s3_f;
    reg [EB-1:0] s3_ex;
    reg [MW-1:0] s3_mx, s3_my;
    reg [RW-1:0] s3_stp;
    reg [TW-1:0] s3_fv;
    always @(posedge clk) begin
        if (ce) begin
            s3_sx  <= s2_sx;
            s3_sub <= s2_sub;
            s3_zs  <= s2_zs;
            s3_ex  <= s2_ex;
            s3_mx  <= s2_mx;
            s3_my  <= {mys[MW-1:1], mys[0] | ylost};
            s3_stp <= stp;
            s3_f   <= s2_f;
            s3_fv  <= s2_fv;
        end
    end

    // ---------------- A4 ----------------
    wire [RW-1:0] sum = {1'b0, s3_mx} + ({1'b0, s3_my} ^ {RW{s3_sub}}) +
                        {{(RW-1){1'b0}}, s3_sub};

    reg [RW-1:0] s4_sum, s4_stp;
    always @(posedge clk) begin
        if (ce) begin
            s4_sum <= sum;
            s4_stp <= s3_stp;
        end
    end
    wire [TW+EB+2:0] side4 = {s3_sx, s3_zs, s3_f, s3_fv, s3_ex};
    wire [TW+EB+2:0] side6;
    SPU_FP_Delay #(.W(TW+EB+3), .D(3)) u_side (.clk(clk), .ce(ce), .d(side4), .q(side6));

    // ---------------- A5-A6 ----------------
    wire [CW-1:0] lz6;
    SPU_FP_LZC2 #(.W(RW), .CW(CW)) u_lzc (.clk(clk), .ce(ce), .d(s4_sum | s4_stp), .lz(lz6));
    wire [RW-1:0] sum6;
    SPU_FP_Delay #(.W(RW), .D(2)) u_sum (.clk(clk), .ce(ce), .d(s4_sum), .q(sum6));

    // ---------------- A7 ----------------
    wire          sx6, zs6, f6;
    wire [TW-1:0] fv6;
    wire [EB-1:0] ex6;
    assign {sx6, zs6, f6, fv6, ex6} = side6;

    reg                 s7_sx, s7_zs, s7_f;
    reg [TW-1:0]        s7_fv;
    reg [RW-1:0]        s7_n;
    reg signed [XW-1:0] s7_e;
    always @(posedge clk) begin
        if (ce) begin
            s7_sx <= sx6;
            s7_zs <= zs6;
            s7_f  <= f6;
            s7_fv <= fv6;
            s7_n  <= sum6 << lz6;
            s7_e  <= $signed({{(XW-EB){1'b0}}, ex6}) + 1 - $signed({{(XW-CW){1'b0}}, lz6});
        end
    end

    SPU_FP_RoundPipe #(.W(RW), .P(P), .EB(EB), .XW(XW)) u_rnd (
        .clk(clk), .resetn(resetn), .ce(ce), .in_valid(vs[6]),
        .sign(s7_sx), .zsign(s7_zs), .e(s7_e), .n(s7_n), .sticky(1'b0),
        .force_en(s7_f), .force_val(s7_fv),
        .next_valid(), .out_valid(out_valid), .y(y));
endmodule

// ---------------------------------------------------------------------------
// SPU_FP32_Add: latency SPU_FP32_ADD_LAT.
// ---------------------------------------------------------------------------
module SPU_FP32_Add (
    input  wire        clk,
    input  wire        resetn,
    input  wire        ce,
    input  wire        in_valid,
    input  wire [31:0] a,
    input  wire [31:0] b,
    output wire        out_valid,
    output wire [31:0] y
);
    SPU_FP_AddCore #(.P(24), .EB(8)) u_core (
        .clk(clk), .resetn(resetn), .ce(ce), .in_valid(in_valid),
        .a(a), .b(b), .out_valid(out_valid), .y(y));
endmodule

// ---------------------------------------------------------------------------
// SPU_FP32_Mul: latency SPU_FP32_MUL_LAT = 7 + 4.
//   M1 unpack, LZC of both significands     M2 normalize inputs
//   M3-M6 24x24 product (DSP pipeline)      M7 1-bit product normalize
//   RP1-RP4 round (subnormal results shifted right in RP2)
// ---------------------------------------------------------------------------
module SPU_FP32_Mul (
    input  wire        clk,
    input  wire        resetn,
    input  wire        ce,
    input  wire        in_valid,
    input  wire [31:0] a,
    input  wire [31:0] b,
    output wire        out_valid,
    output wire [31:0] y
);
    reg [6:0] vs;
    always @(posedge clk) begin
        if (!resetn)
            vs <= 7'd0;
        else if (ce)
            vs <= {vs[5:0], in_valid};
    end

    // ---------------- M1 ----------------
    wire [7:0]  ea     = a[30:23];
    wire [7:0]  eb     = b[30:23];
    wire        a_nan  = (&ea) &&  (|a[22:0]);
    wire        b_nan  = (&eb) &&  (|b[22:0]);
    wire        a_inf  = (&ea) && !(|a[22:0]);
    wire        b_inf  = (&eb) && !(|b[22:0]);
    wire        a_zero = (a[30:0] == 0);
    wire        b_zero = (b[30:0] == 0);
    wire        sp     = a[31] ^ b[31];
    wire        nan    = a_nan | b_nan | (a_inf & b_zero) | (a_zero & b_inf);
    wire [23:0] ma     = {|ea, a[22:0]};
    wire [23:0] mb     = {|eb, b[22:0]};
    wire [4:0]  lza, lzb;
    SPU_FP_LZC #(.W(24), .CW(5)) u_lza (.d(ma), .n(lza));
    SPU_FP_LZC #(.W(24), .CW(5)) u_lzb (.d(mb), .n(lzb));

    reg        s1_s, s1_f;
    reg [31:0] s1_fv;
    reg [23:0] s1_ma, s1_mb;
    reg [4:0]  s1_lza, s1_lzb;
    reg [7:0]  s1_xa, s1_xb;
    always @(posedge clk) begin
        if (ce) begin
            s1_s   <= sp;
            s1_f   <= nan | a_inf | b_inf | a_zero | b_zero;
            s1_fv  <= nan ? 32'h7FC0_0000 :
                      ((a_inf | b_inf) ? {sp, 8'hFF, 23'd0} : {sp, 31'd0});
            s1_ma  <= ma;
            s1_mb  <= mb;
            s1_lza <= lza;
            s1_lzb <= lzb;
            s1_xa  <= {ea[7:1], ea[0] | !(|ea)};
            s1_xb  <= {eb[7:1], eb[0] | !(|eb)};
        end
    end

    // ---------------- M2 ----------------
    reg [23:0]        s2_ma, s2_mb;
    reg signed [12:0] s2_la, s2_lb;
    always @(posedge clk) begin
        if (ce) begin
            s2_ma <= s1_ma << s1_lza;
            s2_mb <= s1_mb << s1_lzb;
            s2_la <= $signed({5'd0, s1_xa}) - $signed({8'd0, s1_lza});
            s2_lb <= $signed({5'd0, s1_xb}) - $signed({8'd0, s1_lzb});
        end
    end

    // ---------------- M3-M6: product ----------------
    reg [47:0]        q1, q2, q3, q4;
    reg signed [12:0] s3_ls, s4_ea, s4_eb, s5_ea, s5_eb, s6_ea, s6_eb;
    always @(posedge clk) begin
        if (ce) begin
            q1    <= s2_ma * s2_mb;
            q2    <= q1;
            q3    <= q2;
            q4    <= q3;
            s3_ls <= s2_la + s2_lb;
            // biased exponent with the product MSB at bit 47 / 46
            s4_ea <= s3_ls - 13'sd126;
            s4_eb <= s3_ls - 13'sd127;
            s5_ea <= s4_ea;
            s5_eb <= s4_eb;
            s6_ea <= s5_ea;
            s6_eb <= s5_eb;
        end
    end
    wire [33:0] side1 = {s1_s, s1_f, s1_fv};
    wire [33:0] side6;
    SPU_FP_Delay #(.W(34), .D(5)) u_side (.clk(clk), .ce(ce), .d(side1), .q(side6));

    // ---------------- M7 ----------------
    reg               s7_s, s7_f;
    reg [31:0]        s7_fv;
    reg [47:0]        s7_n;
    reg signed [12:0] s7_e;
    always @(posedge clk) begin
        if (ce) begin
            {s7_s, s7_f, s7_fv} <= side6;
            s7_n <= q4[47] ? q4 : {q4[46:0], 1'b0};
            s7_e <= q4[47] ? s6_ea : s6_eb;
        end
    end

    SPU_FP_RoundPipe #(.W(48), .P(24), .EB(8), .XW(13)) u_rnd (
        .clk(clk), .resetn(resetn), .ce(ce), .in_valid(vs[6]),
        .sign(s7_s), .zsign(s7_s), .e(s7_e), .n(s7_n), .sticky(1'b0),
        .force_en(s7_f), .force_val(s7_fv),
        .next_valid(), .out_valid(out_valid), .y(y));
endmodule

// ---------------------------------------------------------------------------
// FMA window case for one product-normalization variant (PB = 0: product MSB
// at bit 47; PB = 1: MSB at bit 46, product shifted left 1 more).  Same
// window rules as 5.B: P (48 bits, LSB exponent lp) and c (24 bits, LSB
// exponent lc) are added exactly when -26 <= dd = lc-lp <= 50; outside that
// range the smaller term is below 1 unit of a window with >= 3 bits under the
// rounding point and is replaced by a sticky 1.
// ---------------------------------------------------------------------------
module SPU_FP_FMACase #(
    parameter PB = 0
) (
    input  wire signed [12:0] dd,
    input  wire signed [12:0] lp,
    input  wire signed [12:0] lc,
    input  wire               czero,
    output reg                tp1,
    output reg                tc1,
    output reg  [4:0]         shp,
    output reg  [5:0]         shc,
    output reg  signed [12:0] ls
);
    wire signed [12:0] ndd = -dd;
    always @* begin
        tp1 = 1'b0;
        tc1 = 1'b0;
        shp = PB;
        shc = 6'd0;
        ls  = lp;
        if (czero) begin
            // tp = product, tc = 0 (c significand is zero)
        end else if (dd > 50) begin
            tp1 = 1'b1;
            shc = 6'd3;
            ls  = lc - 13'sd3;
        end else if (dd < -26) begin
            tc1 = 1'b1;
            shp = 3 + PB;
            ls  = lp - 13'sd3;
        end else if (dd >= 0) begin
            shc = dd[5:0];
        end else begin
            shp = ndd[4:0] + PB;
            ls  = lc;
        end
    end
endmodule

// ---------------------------------------------------------------------------
// SPU_FP32_FMA: y = a*b + c with one rounding.  Latency SPU_FP32_FMA_LAT =
// 12 + 4.
//   F1 unpack, LZC of a, b, c, special values   F2 normalize a, b, c
//   F3-F6 product (DSP); in parallel: exponents, dd for both product
//         normalizations, window case, exponent/stopper limits
//   F7 pick variant from product bit 47, place product and c in the
//      76-bit window       F8 tp+tc, tp-tc, tc-tp, decode stopper
//   F9 pick the non-negative result   F10-F11 LZC
//   F12 normalize shift    RP1-RP4 round
// ---------------------------------------------------------------------------
module SPU_FP32_FMA (
    input  wire        clk,
    input  wire        resetn,
    input  wire        ce,
    input  wire        in_valid,
    input  wire [31:0] a,
    input  wire [31:0] b,
    input  wire [31:0] c,
    output wire        out_valid,
    output wire [31:0] y
);
    localparam integer SW = 76;

    reg [11:0] vs;
    always @(posedge clk) begin
        if (!resetn)
            vs <= 12'd0;
        else if (ce)
            vs <= {vs[10:0], in_valid};
    end

    // ---------------- F1 ----------------
    wire [7:0]  ea     = a[30:23];
    wire [7:0]  eb     = b[30:23];
    wire [7:0]  ec     = c[30:23];
    wire        a_nan  = (&ea) &&  (|a[22:0]);
    wire        b_nan  = (&eb) &&  (|b[22:0]);
    wire        c_nan  = (&ec) &&  (|c[22:0]);
    wire        a_inf  = (&ea) && !(|a[22:0]);
    wire        b_inf  = (&eb) && !(|b[22:0]);
    wire        c_inf  = (&ec) && !(|c[22:0]);
    wire        a_zero = (a[30:0] == 0);
    wire        b_zero = (b[30:0] == 0);
    wire        c_zero = (c[30:0] == 0);
    wire        sp     = a[31] ^ b[31];
    wire        sc     = c[31];
    wire        p_inf  = a_inf | b_inf;
    wire        p_zero = a_zero | b_zero;
    wire        nan    = a_nan | b_nan | c_nan | (a_inf & b_zero) | (a_zero & b_inf) |
                         (p_inf & c_inf & (sp ^ sc));
    wire [23:0] ma     = {|ea, a[22:0]};
    wire [23:0] mb     = {|eb, b[22:0]};
    wire [23:0] mc     = {|ec, c[22:0]};
    wire [4:0]  lza, lzb, lzc;
    SPU_FP_LZC #(.W(24), .CW(5)) u_lza (.d(ma), .n(lza));
    SPU_FP_LZC #(.W(24), .CW(5)) u_lzb (.d(mb), .n(lzb));
    SPU_FP_LZC #(.W(24), .CW(5)) u_lzc (.d(mc), .n(lzc));

    reg        s1_sp, s1_sc, s1_cz, s1_f;
    reg [31:0] s1_fv;
    reg [23:0] s1_ma, s1_mb, s1_mc;
    reg [4:0]  s1_lza, s1_lzb, s1_lzc;
    reg [7:0]  s1_xa, s1_xb, s1_xc;
    always @(posedge clk) begin
        if (ce) begin
            s1_sp  <= sp;
            s1_sc  <= sc;
            s1_cz  <= c_zero;
            s1_f   <= nan | p_inf | c_inf | p_zero;
            s1_fv  <= nan ? 32'h7FC0_0000 :
                      ((p_inf | c_inf) ? {(p_inf ? sp : sc), 8'hFF, 23'd0} :
                       (c_zero ? {sp & sc, 31'd0} : c));
            s1_ma  <= ma;
            s1_mb  <= mb;
            s1_mc  <= mc;
            s1_lza <= lza;
            s1_lzb <= lzb;
            s1_lzc <= lzc;
            s1_xa  <= {ea[7:1], ea[0] | !(|ea)};
            s1_xb  <= {eb[7:1], eb[0] | !(|eb)};
            s1_xc  <= {ec[7:1], ec[0] | !(|ec)};
        end
    end

    // ---------------- F2 ----------------
    reg [23:0]        s2_ma, s2_mb, s2_mc;
    reg signed [12:0] s2_la, s2_lb, s2_lc;
    always @(posedge clk) begin
        if (ce) begin
            s2_ma <= s1_ma << s1_lza;
            s2_mb <= s1_mb << s1_lzb;
            s2_mc <= s1_mc << s1_lzc;
            s2_la <= $signed({5'd0, s1_xa}) - $signed({8'd0, s1_lza});
            s2_lb <= $signed({5'd0, s1_xb}) - $signed({8'd0, s1_lzb});
            // LSB exponent of the normalized c significand
            s2_lc <= $signed({5'd0, s1_xc}) - $signed({8'd0, s1_lzc}) - 13'sd150;
        end
    end

    // ---------------- F3-F6 ----------------
    reg [47:0]        q1, q2, q3, q4;
    reg signed [12:0] s3_lpa, s3_lpb, s3_lc;
    reg signed [12:0] s4_dda, s4_ddb, s4_lpa, s4_lpb, s4_lc;
    always @(posedge clk) begin
        if (ce) begin
            q1     <= s2_ma * s2_mb;
            q2     <= q1;
            q3     <= q2;
            q4     <= q3;
            // product LSB exponent: variant A (MSB at 47) / B (MSB at 46,
            // normalized product = q << 1)
            s3_lpa <= s2_la + s2_lb - 13'sd300;
            s3_lpb <= s2_la + s2_lb - 13'sd301;
            s3_lc  <= s2_lc;
            s4_dda <= s3_lc - s3_lpa;
            s4_ddb <= s3_lc - s3_lpb;
            s4_lpa <= s3_lpa;
            s4_lpb <= s3_lpb;
            s4_lc  <= s3_lc;
        end
    end

    wire cz4;
    SPU_FP_Delay #(.W(1), .D(3)) u_cz (.clk(clk), .ce(ce), .d(s1_cz), .q(cz4));

    wire               tp1a, tc1a, tp1b, tc1b;
    wire [4:0]         shpa, shpb;
    wire [5:0]         shca, shcb;
    wire signed [12:0] lsa, lsb;
    SPU_FP_FMACase #(.PB(0)) u_case_a (
        .dd(s4_dda), .lp(s4_lpa), .lc(s4_lc), .czero(cz4),
        .tp1(tp1a), .tc1(tc1a), .shp(shpa), .shc(shca), .ls(lsa));
    SPU_FP_FMACase #(.PB(1)) u_case_b (
        .dd(s4_ddb), .lp(s4_lpb), .lc(s4_lc), .czero(cz4),
        .tp1(tp1b), .tc1(tc1b), .shp(shpb), .shc(shcb), .ls(lsb));

    reg               s5_tp1a, s5_tc1a, s5_tp1b, s5_tc1b;
    reg [4:0]         s5_shpa, s5_shpb;
    reg [5:0]         s5_shca, s5_shcb;
    reg signed [12:0] s5_lsa, s5_lsb;
    always @(posedge clk) begin
        if (ce) begin
            s5_tp1a <= tp1a;  s5_tc1a <= tc1a;  s5_shpa <= shpa;  s5_shca <= shca;
            s5_tp1b <= tp1b;  s5_tc1b <= tc1b;  s5_shpb <= shpb;  s5_shcb <= shcb;
            s5_lsa  <= lsa;
            s5_lsb  <= lsb;
        end
    end

    // F6: exponent with the window MSB at bit 75 (E0 = ls + 75 + 127) and the
    // normalize-shift limit lm = E0 - 1 (stopper at bit 75 - lm)
    wire signed [12:0] lma = s5_lsa + 13'sd201;
    wire signed [12:0] lmb = s5_lsb + 13'sd201;

    reg               s6_tp1a, s6_tc1a, s6_tp1b, s6_tc1b;
    reg [4:0]         s6_shpa, s6_shpb;
    reg [5:0]         s6_shca, s6_shcb;
    reg signed [12:0] s6_e0a, s6_e0b;
    reg [6:0]         s6_lma, s6_lmb;
    reg               s6_le0a, s6_le0b, s6_oka, s6_okb;
    always @(posedge clk) begin
        if (ce) begin
            s6_tp1a <= s5_tp1a;  s6_tc1a <= s5_tc1a;  s6_shpa <= s5_shpa;  s6_shca <= s5_shca;
            s6_tp1b <= s5_tp1b;  s6_tc1b <= s5_tc1b;  s6_shpb <= s5_shpb;  s6_shcb <= s5_shcb;
            s6_e0a  <= s5_lsa + 13'sd202;
            s6_e0b  <= s5_lsb + 13'sd202;
            s6_lma  <= lma[6:0];
            s6_lmb  <= lmb[6:0];
            s6_le0a <= (s5_lsa <= -13'sd201);
            s6_le0b <= (s5_lsb <= -13'sd201);
            s6_oka  <= (s5_lsa > -13'sd201) && (s5_lsa <= -13'sd126);
            s6_okb  <= (s5_lsb > -13'sd201) && (s5_lsb <= -13'sd126);
        end
    end

    wire [23:0] mc6;
    SPU_FP_Delay #(.W(24), .D(4)) u_mc (.clk(clk), .ce(ce), .d(s2_mc), .q(mc6));
    wire [1:0] sg6;
    SPU_FP_Delay #(.W(2), .D(5)) u_sg (.clk(clk), .ce(ce), .d({s1_sp, s1_sc}), .q(sg6));
    wire [32:0] fs1 = {s1_f, s1_fv};
    wire [32:0] fs10;
    SPU_FP_Delay #(.W(33), .D(10)) u_fs (.clk(clk), .ce(ce), .d(fs1), .q(fs10));

    // ---------------- F7 ----------------
    wire       pa  = q4[47];
    wire [4:0] shp = pa ? s6_shpa : s6_shpb;
    wire [5:0] shc = pa ? s6_shca : s6_shcb;
    wire       tp1 = pa ? s6_tp1a : s6_tp1b;
    wire       tc1 = pa ? s6_tc1a : s6_tc1b;

    reg [SW-1:0]      s7_tp, s7_tc;
    reg               s7_sp, s7_sc, s7_le0, s7_ok;
    reg signed [12:0] s7_e0;
    reg [6:0]         s7_lm;
    always @(posedge clk) begin
        if (ce) begin
            s7_tp  <= tp1 ? {{(SW-1){1'b0}}, 1'b1} : ({{(SW-48){1'b0}}, q4} << shp);
            s7_tc  <= tc1 ? {{(SW-1){1'b0}}, 1'b1} : ({{(SW-24){1'b0}}, mc6} << shc);
            s7_sp  <= sg6[1];
            s7_sc  <= sg6[0];
            s7_e0  <= pa ? s6_e0a : s6_e0b;
            s7_lm  <= pa ? s6_lma : s6_lmb;
            s7_le0 <= pa ? s6_le0a : s6_le0b;
            s7_ok  <= pa ? s6_oka : s6_okb;
        end
    end

    // ---------------- F8 ----------------
    // tp + tc never carries out of the window; for a subtraction the sign of
    // tp - tc picks tp - tc or tc - tp
    wire          eff  = s7_sp ^ s7_sc;
    wire [SW-1:0] radd = s7_tp + s7_tc;
    wire [SW:0]   rsub = {1'b0, s7_tp} - {1'b0, s7_tc};
    wire [SW-1:0] r2   = s7_tc - s7_tp;
    reg  [SW-1:0] stp;
    integer       k;
    always @* begin
        for (k = 0; k < SW; k = k + 1)
            stp[k] = s7_ok && (s7_lm == SW - 1 - k);
        stp[SW-1] = stp[SW-1] | s7_le0;
    end

    reg [SW-1:0]      s8_radd, s8_r2, s8_stp;
    reg [SW:0]        s8_rsub;
    reg               s8_eff, s8_sp, s8_sc;
    reg signed [12:0] s8_e0;
    always @(posedge clk) begin
        if (ce) begin
            s8_radd <= radd;
            s8_rsub <= rsub;
            s8_r2   <= r2;
            s8_eff  <= eff;
            s8_sp   <= s7_sp;
            s8_sc   <= s7_sc;
            s8_stp  <= stp;
            s8_e0   <= s7_e0;
        end
    end

    // ---------------- F9: pick the non-negative result ----------------
    wire use1 = !s8_eff | !s8_rsub[SW];

    reg [SW-1:0]      s9_sum, s9_stp;
    reg               s9_sg;
    reg signed [12:0] s9_e0;
    always @(posedge clk) begin
        if (ce) begin
            s9_sum <= !use1 ? s8_r2 : (s8_eff ? s8_rsub[SW-1:0] : s8_radd);
            s9_sg  <= use1 ? s8_sp : s8_sc;
            s9_stp <= s8_stp;
            s9_e0  <= s8_e0;
        end
    end

    // ---------------- F10-F11 ----------------
    wire [6:0] lz10;
    SPU_FP_LZC2 #(.W(SW), .CW(7)) u_lzs (.clk(clk), .ce(ce), .d(s9_sum | s9_stp), .lz(lz10));
    wire [SW+13:0] d8 = {s9_sg, s9_e0, s9_sum};
    wire [SW+13:0] d10;
    SPU_FP_Delay #(.W(SW+14), .D(2)) u_d10 (.clk(clk), .ce(ce), .d(d8), .q(d10));
    wire               sg10  = d10[SW+13];
    wire signed [12:0] e010  = d10[SW+12:SW];
    wire [SW-1:0]      sum10 = d10[SW-1:0];

    // ---------------- F12 ----------------
    reg               s11_sg, s11_f;
    reg [31:0]        s11_fv;
    reg [SW-1:0]      s11_n;
    reg signed [12:0] s11_e;
    always @(posedge clk) begin
        if (ce) begin
            s11_sg <= sg10;
            {s11_f, s11_fv} <= fs10;
            s11_n  <= sum10 << lz10;
            s11_e  <= e010 - $signed({6'd0, lz10});
        end
    end

    // exact cancellation returns +0
    SPU_FP_RoundPipe #(.W(SW), .P(24), .EB(8), .XW(13)) u_rnd (
        .clk(clk), .resetn(resetn), .ce(ce), .in_valid(vs[11]),
        .sign(s11_sg), .zsign(1'b0), .e(s11_e), .n(s11_n), .sticky(1'b0),
        .force_en(s11_f), .force_val(s11_fv),
        .next_valid(), .out_valid(out_valid), .y(y));
endmodule

// ---------------------------------------------------------------------------
// SPU_FP64_AccF32: y = acc + f64(x), f64 RNE.  Latency SPU_FP64_ACC_LAT =
// 2 (convert: LZC / pack) + SPU_FP_ADD_LAT.
// ---------------------------------------------------------------------------
module SPU_FP64_AccF32 (
    input  wire        clk,
    input  wire        resetn,
    input  wire        ce,
    input  wire        in_valid,
    input  wire [63:0] acc,
    input  wire [31:0] x,
    output wire        out_valid,
    output wire [63:0] y
);
    reg [1:0] vs;
    always @(posedge clk) begin
        if (!resetn)
            vs <= 2'd0;
        else if (ce)
            vs <= {vs[0], in_valid};
    end

    // ---------------- C1 ----------------
    wire [7:0] ex = x[30:23];
    wire [4:0] x_lz;
    SPU_FP_LZC #(.W(23), .CW(5)) u_lzc (.d(x[22:0]), .n(x_lz));

    reg [63:0] c1_acc;
    reg        c1_s, c1_nan, c1_inf, c1_zero, c1_sub;
    reg [7:0]  c1_ex;
    reg [22:0] c1_fr;
    reg [4:0]  c1_lz;
    always @(posedge clk) begin
        if (ce) begin
            c1_acc  <= acc;
            c1_s    <= x[31];
            c1_nan  <= (&ex) &&  (|x[22:0]);
            c1_inf  <= (&ex) && !(|x[22:0]);
            c1_zero <= (x[30:0] == 0);
            c1_sub  <= (ex == 0);
            c1_ex   <= ex;
            c1_fr   <= x[22:0];
            c1_lz   <= x_lz;
        end
    end

    // ---------------- C2 ----------------
    // f32 subnormal: value = f * 2^-149, MSB at bit (22 - lz)
    wire [22:0] sub_frac = (c1_fr << c1_lz) << 1;
    wire [10:0] sub_exp  = 11'd896 - {6'd0, c1_lz};

    reg [63:0] c2_acc, c2_x;
    always @(posedge clk) begin
        if (ce) begin
            c2_acc <= c1_acc;
            if (c1_nan)
                c2_x <= 64'h7FF8_0000_0000_0000;
            else if (c1_inf)
                c2_x <= {c1_s, 11'h7FF, 52'd0};
            else if (c1_zero)
                c2_x <= {c1_s, 63'd0};
            else if (c1_sub)
                c2_x <= {c1_s, sub_exp, sub_frac, 29'd0};
            else
                c2_x <= {c1_s, {3'b000, c1_ex} + 11'd896, c1_fr, 29'd0};
        end
    end

    SPU_FP_AddCore #(.P(53), .EB(11)) u_add (
        .clk(clk), .resetn(resetn), .ce(ce), .in_valid(vs[1]),
        .a(c2_acc), .b(c2_x), .out_valid(out_valid), .y(y));
endmodule

// ---------------------------------------------------------------------------
// Iterative IEEE divider for a generic format, one quotient bit per cycle.
// Latency (start -> done) = 3 + (P + 2) + 1 + 4:
//   U1 unpack, LZC stage 1     U2 LZC stage 2      N normalize, load
//   P+2 iterations             Q quotient 1-bit normalize, sticky
//   RP1-RP4 round
// f32: 34 (SPU_FP32_DIV_LAT), f64: 63 (SPU_FP64_DIVCORE_LAT).
// ---------------------------------------------------------------------------
module SPU_FP_DivCore #(
    parameter P  = 24,
    parameter EB = 8
) (
    input  wire            clk,
    input  wire            resetn,
    input  wire            start,
    input  wire [EB+P-1:0] a,
    input  wire [EB+P-1:0] b,
    output reg             busy,
    output wire            done,
    output wire [EB+P-1:0] y
);
    localparam integer TW   = EB + P;
    localparam integer FW   = P - 1;
    localparam integer K    = P + 1;            // quotient = floor(ma * 2^K / mb)
    localparam integer QW   = K + 1;
    localparam integer XW   = EB + 5;
    localparam integer CW   = $clog2(P + 1);
    localparam integer NW   = $clog2(QW + 1);
    localparam integer BIAS = (1 << (EB - 1)) - 1;
    localparam [TW-1:0] QNAN = {1'b0, {EB{1'b1}}, 1'b1, {(P-2){1'b0}}};

    wire go = start & !busy;

    // ---------------- U1 ----------------
    wire          sa     = a[TW-1];
    wire          sb     = b[TW-1];
    wire [EB-1:0] ea     = a[TW-2:FW];
    wire [EB-1:0] eb     = b[TW-2:FW];
    wire          a_nan  = (&ea) &&  (|a[FW-1:0]);
    wire          b_nan  = (&eb) &&  (|b[FW-1:0]);
    wire          a_inf  = (&ea) && !(|a[FW-1:0]);
    wire          b_inf  = (&eb) && !(|b[FW-1:0]);
    wire          a_zero = (a[TW-2:0] == 0);
    wire          b_zero = (b[TW-2:0] == 0);
    wire          sq     = sa ^ sb;
    wire          nan    = a_nan | b_nan | (a_zero & b_zero) | (a_inf & b_inf);
    wire [P-1:0]  ma     = {|ea, a[FW-1:0]};
    wire [P-1:0]  mb     = {|eb, b[FW-1:0]};
    wire [CW-1:0] lza, lzb;
    SPU_FP_LZC2 #(.W(P), .CW(CW)) u_lza (.clk(clk), .ce(1'b1), .d(ma), .lz(lza));
    SPU_FP_LZC2 #(.W(P), .CW(CW)) u_lzb (.clk(clk), .ce(1'b1), .d(mb), .lz(lzb));

    reg          u1v, u1_s, u1_f;
    reg [TW-1:0] u1_fv;
    reg [P-1:0]  u1_ma, u1_mb;
    reg [EB-1:0] u1_xa, u1_xb;
    always @(posedge clk) begin
        if (!resetn)
            u1v <= 1'b0;
        else
            u1v <= go;
        u1_s  <= sq;
        u1_f  <= nan | a_inf | b_zero | a_zero | b_inf;
        u1_fv <= nan ? QNAN :
                 ((a_inf | b_zero) ? {sq, {EB{1'b1}}, {FW{1'b0}}} : {sq, {(TW-1){1'b0}}});
        u1_ma <= ma;
        u1_mb <= mb;
        u1_xa <= {ea[EB-1:1], ea[0] | !(|ea)};
        u1_xb <= {eb[EB-1:1], eb[0] | !(|eb)};
    end

    // ---------------- U2 ----------------
    reg          u2v;
    reg [P-1:0]  u2_ma, u2_mb;
    reg [EB-1:0] u2_xa, u2_xb;
    always @(posedge clk) begin
        if (!resetn)
            u2v <= 1'b0;
        else
            u2v <= u1v;
        u2_ma <= u1_ma;
        u2_mb <= u1_mb;
        u2_xa <= u1_xa;
        u2_xb <= u1_xb;
    end

    // ---------------- N + iterations ----------------
    reg                 run, fin;
    reg [NW-1:0]        cnt;
    reg [P:0]           rem;
    reg [P-1:0]         dv;
    reg [QW-1:0]        q;
    reg                 h_s, h_f;
    reg [TW-1:0]        h_fv;
    reg signed [XW-1:0] la, lb, xd, e0, e1;

    wire [P:0] diff  = rem - {1'b0, dv};
    wire       q_bit = !diff[P];

    always @(posedge clk) begin
        if (!resetn) begin
            run <= 1'b0;
            fin <= 1'b0;
            cnt <= {NW{1'b0}};
        end else begin
            fin <= 1'b0;
            if (u2v) begin
                run <= 1'b1;
                cnt <= QW;
            end else if (run) begin
                cnt <= cnt - 1'b1;
                if (cnt == 1) begin
                    run <= 1'b0;
                    fin <= 1'b1;
                end
            end
        end
        if (u2v) begin
            rem <= {1'b0, u2_ma << lza};
            dv  <= u2_mb << lzb;
            q   <= {QW{1'b0}};
            la  <= $signed({{(XW-EB){1'b0}}, u2_xa}) - $signed({{(XW-CW){1'b0}}, lza});
            lb  <= $signed({{(XW-EB){1'b0}}, u2_xb}) - $signed({{(XW-CW){1'b0}}, lzb});
        end else if (run) begin
            q   <= {q[QW-2:0], q_bit};
            rem <= q_bit ? {diff[P-1:0], 1'b0} : {rem[P-1:0], 1'b0};
        end
        // quotient exponent, settled long before the iterations end
        xd <= la - lb;
        e0 <= xd + BIAS;
        e1 <= xd + (BIAS - 1);
    end

    // special values captured at U1 are held for the whole operation
    always @(posedge clk) begin
        if (u1v) begin
            h_s  <= u1_s;
            h_f  <= u1_f;
            h_fv <= u1_fv;
        end
    end

    // ---------------- Q: quotient MSB at QW-1 or QW-2 ----------------
    reg                 qv, q_s, q_f, q_st;
    reg [TW-1:0]        q_fv;
    reg [QW-1:0]        q_n;
    reg signed [XW-1:0] q_e;
    always @(posedge clk) begin
        if (!resetn)
            qv <= 1'b0;
        else
            qv <= fin;
        q_s  <= h_s;
        q_f  <= h_f;
        q_fv <= h_fv;
        q_n  <= q[QW-1] ? q : {q[QW-2:0], 1'b0};
        q_e  <= q[QW-1] ? e0 : e1;
        q_st <= |rem;
    end

    wire rnd_next;
    SPU_FP_RoundPipe #(.W(QW), .P(P), .EB(EB), .XW(XW)) u_rnd (
        .clk(clk), .resetn(resetn), .ce(1'b1), .in_valid(qv),
        .sign(q_s), .zsign(q_s), .e(q_e), .n(q_n), .sticky(q_st),
        .force_en(q_f), .force_val(q_fv),
        .next_valid(rnd_next), .out_valid(done), .y(y));

    always @(posedge clk) begin
        if (!resetn)
            busy <= 1'b0;
        else if (go)
            busy <= 1'b1;
        else if (rnd_next)
            busy <= 1'b0;
    end
endmodule

// ---------------------------------------------------------------------------
// SPU_FP32_Div: f32 a/b.  Latency SPU_FP32_DIV_LAT.
// ---------------------------------------------------------------------------
module SPU_FP32_Div (
    input  wire        clk,
    input  wire        resetn,
    input  wire        start,
    input  wire [31:0] a,
    input  wire [31:0] b,
    output wire        busy,
    output wire        done,
    output wire [31:0] y
);
    SPU_FP_DivCore #(.P(24), .EB(8)) u_core (
        .clk(clk), .resetn(resetn), .start(start), .a(a), .b(b),
        .busy(busy), .done(done), .y(y));
endmodule

// ---------------------------------------------------------------------------
// SPU_FP64_DivToF32: f32(f64(a/b)) - f64 division rounded to f64 (RNE), then
// rounded to f32 (RNE), exactly as (float)(double_a / double_b).
// Latency SPU_FP64_DIVTOF32_LAT = SPU_FP64_DIVCORE_LAT + 1 + 4.
// ---------------------------------------------------------------------------
module SPU_FP64_DivToF32 (
    input  wire        clk,
    input  wire        resetn,
    input  wire        start,
    input  wire [63:0] a,
    input  wire [63:0] b,
    output reg         busy,
    output wire        done,
    output wire [31:0] y
);
    wire go = start & !busy;

    wire        core_done;
    wire [63:0] q64;
    SPU_FP_DivCore #(.P(53), .EB(11)) u_core (
        .clk(clk), .resetn(resetn), .start(go), .a(a), .b(b),
        .busy(), .done(core_done), .y(q64));

    // ---------------- C1: f64 -> f32 operands ----------------
    wire [10:0] e64 = q64[62:52];

    reg               c1v, c1_s, c1_f;
    reg [31:0]        c1_fv;
    reg [52:0]        c1_n;
    reg signed [12:0] c1_e;
    always @(posedge clk) begin
        if (!resetn)
            c1v <= 1'b0;
        else
            c1v <= core_done;
        c1_s  <= q64[63];
        c1_f  <= (&e64) || (e64 == 0);
        c1_fv <= (&e64) ? ((|q64[51:0]) ? 32'h7FC0_0000 : {q64[63], 8'hFF, 23'd0})
                        : {q64[63], 31'd0};   // zero or f64 subnormal -> f32 zero
        c1_n  <= {1'b1, q64[51:0]};
        c1_e  <= $signed({2'b00, e64}) - 13'sd896;
    end

    wire rnd_next;
    SPU_FP_RoundPipe #(.W(53), .P(24), .EB(8), .XW(13)) u_rnd (
        .clk(clk), .resetn(resetn), .ce(1'b1), .in_valid(c1v),
        .sign(c1_s), .zsign(c1_s), .e(c1_e), .n(c1_n), .sticky(1'b0),
        .force_en(c1_f), .force_val(c1_fv),
        .next_valid(rnd_next), .out_valid(done), .y(y));

    always @(posedge clk) begin
        if (!resetn)
            busy <= 1'b0;
        else if (go)
            busy <= 1'b1;
        else if (rnd_next)
            busy <= 1'b0;
    end
endmodule

// ---------------------------------------------------------------------------
// SPU_FP64_RecipToF32: f32(f64(1/a)).  Latency SPU_FP64_RECIPTOF32_LAT.
// ---------------------------------------------------------------------------
module SPU_FP64_RecipToF32 (
    input  wire        clk,
    input  wire        resetn,
    input  wire        start,
    input  wire [63:0] a,
    output wire        busy,
    output wire        done,
    output wire [31:0] y
);
    SPU_FP64_DivToF32 u_div (
        .clk(clk), .resetn(resetn), .start(start),
        .a(64'h3FF0_0000_0000_0000), .b(a),
        .busy(busy), .done(done), .y(y));
endmodule

// ---------------------------------------------------------------------------
// SPU_FP32_Sqrt: digit-by-digit square root, one result bit per cycle.
// Latency SPU_FP32_SQRT_LAT = 2 + 26 + 1 + 4:
//   U unpack, LZC     N normalize, even exponent, load     26 iterations
//   Q root 1-bit normalize, sticky                         RP1-RP4 round
// ---------------------------------------------------------------------------
module SPU_FP32_Sqrt (
    input  wire        clk,
    input  wire        resetn,
    input  wire        start,
    input  wire [31:0] a,
    output reg         busy,
    output wire        done,
    output wire [31:0] y
);
    wire go = start & !busy;

    // ---------------- U ----------------
    wire [7:0]  ea     = a[30:23];
    wire        a_nan  = (&ea) &&  (|a[22:0]);
    wire        a_inf  = (&ea) && !(|a[22:0]);
    wire        a_zero = (a[30:0] == 0);
    wire [23:0] ma     = {|ea, a[22:0]};
    wire [4:0]  a_lz;
    SPU_FP_LZC #(.W(24), .CW(5)) u_lza (.d(ma), .n(a_lz));

    reg        uv, u_f;
    reg [31:0] u_fv;
    reg [23:0] u_ma;
    reg [4:0]  u_lz;
    reg [7:0]  u_xa;
    always @(posedge clk) begin
        if (!resetn)
            uv <= 1'b0;
        else
            uv <= go;
        u_f  <= a_nan | (a[31] & !a_zero) | a_zero | a_inf;
        u_fv <= (a_nan | (a[31] & !a_zero)) ? 32'h7FC0_0000 :
                (a_zero ? {a[31], 31'd0} : 32'h7F80_0000);
        u_ma <= ma;
        u_lz <= a_lz;
        u_xa <= {ea[7:1], ea[0] | !(|ea)};
    end

    // ---------------- N + iterations ----------------
    // value = (ma << lz) * 2^E0, E0 = xa - lz - 150; make E even
    wire        par = u_xa[0] ^ u_lz[0];
    wire [23:0] mn  = u_ma << u_lz;
    wire [24:0] m1  = par ? {mn, 1'b0} : {1'b0, mn};

    reg                run, fin;
    reg [4:0]          cnt;
    reg [51:0]         r_m;     // radicand bits, consumed two per cycle
    reg [29:0]         r_rem;
    reg [25:0]         r_root;
    reg                r_par;
    reg signed [12:0]  r_e0, r_e1, r_t, r_ha, r_hb;
    reg                h_f;
    reg [31:0]         h_fv;

    wire [29:0] rem_sh = {r_rem[27:0], r_m[51:50]};
    wire [29:0] trial  = {2'b00, r_root, 2'b01};
    wire [29:0] rdiff  = rem_sh - trial;
    wire        r_bit  = (rem_sh >= trial);

    always @(posedge clk) begin
        if (!resetn) begin
            run <= 1'b0;
            fin <= 1'b0;
            cnt <= 5'd0;
        end else begin
            fin <= 1'b0;
            if (uv) begin
                run <= 1'b1;
                cnt <= 5'd26;
            end else if (run) begin
                cnt <= cnt - 1'b1;
                if (cnt == 1) begin
                    run <= 1'b0;
                    fin <= 1'b1;
                end
            end
        end
        if (uv) begin
            r_m    <= {1'b0, m1, 26'd0};
            r_rem  <= 30'd0;
            r_root <= 26'd0;
            r_par  <= par;
            r_e0   <= $signed({5'd0, u_xa}) - $signed({8'd0, u_lz}) - 13'sd150;
            h_f    <= u_f;
            h_fv   <= u_fv;
        end else if (run) begin
            r_m    <= {r_m[49:0], 2'b00};
            r_rem  <= r_bit ? rdiff : rem_sh;
            r_root <= {r_root[24:0], r_bit};
        end
        // result exponent: root = sqrt(m1 * 2^26), value = root * 2^((E-26)/2),
        // biased exponent with the root MSB at bit 25 = 152 + (E-26)/2
        r_e1 <= r_e0 - {12'd0, r_par};
        r_t  <= r_e1 - 13'sd26;
        r_ha <= (r_t >>> 1) + 13'sd152;
        r_hb <= (r_t >>> 1) + 13'sd151;
    end

    // ---------------- Q ----------------
    reg               qv, q_f, q_st;
    reg [31:0]        q_fv;
    reg [25:0]        q_n;
    reg signed [12:0] q_e;
    always @(posedge clk) begin
        if (!resetn)
            qv <= 1'b0;
        else
            qv <= fin;
        q_f  <= h_f;
        q_fv <= h_fv;
        q_n  <= r_root[25] ? r_root : {r_root[24:0], 1'b0};
        q_e  <= r_root[25] ? r_ha : r_hb;
        q_st <= |r_rem;
    end

    wire rnd_next;
    SPU_FP_RoundPipe #(.W(26), .P(24), .EB(8), .XW(13)) u_rnd (
        .clk(clk), .resetn(resetn), .ce(1'b1), .in_valid(qv),
        .sign(1'b0), .zsign(1'b0), .e(q_e), .n(q_n), .sticky(q_st),
        .force_en(q_f), .force_val(q_fv),
        .next_valid(rnd_next), .out_valid(done), .y(y));

    always @(posedge clk) begin
        if (!resetn)
            busy <= 1'b0;
        else if (go)
            busy <= 1'b1;
        else if (rnd_next)
            busy <= 1'b0;
    end
endmodule

// ---------------------------------------------------------------------------
// SPU_FP32_ToF16: f32 -> f16 RNE (subnormal f16, overflow to inf).
// Latency SPU_FP32_TOF16_LAT = 1 + 4.  f32 subnormals (< 2^-126) are far
// below half the smallest f16 subnormal (2^-25) and return a signed zero.
// ---------------------------------------------------------------------------
module SPU_FP32_ToF16 (
    input  wire        clk,
    input  wire        resetn,
    input  wire        ce,
    input  wire        in_valid,
    input  wire [31:0] a,
    output wire        out_valid,
    output wire [15:0] y
);
    wire [7:0] ea = a[30:23];

    reg               v1, s1_s, s1_f;
    reg [15:0]        s1_fv;
    reg [23:0]        s1_n;
    reg signed [12:0] s1_e;
    always @(posedge clk) begin
        if (!resetn)
            v1 <= 1'b0;
        else if (ce)
            v1 <= in_valid;
        if (ce) begin
            s1_s  <= a[31];
            s1_f  <= (&ea) || (ea == 0);
            s1_fv <= (&ea) ? ((|a[22:0]) ? 16'h7E00 : {a[31], 5'h1F, 10'd0})
                           : {a[31], 15'd0};
            s1_n  <= {1'b1, a[22:0]};
            s1_e  <= $signed({5'd0, ea}) - 13'sd112;
        end
    end

    SPU_FP_RoundPipe #(.W(24), .P(11), .EB(5), .XW(13)) u_rnd (
        .clk(clk), .resetn(resetn), .ce(ce), .in_valid(v1),
        .sign(s1_s), .zsign(s1_s), .e(s1_e), .n(s1_n), .sticky(1'b0),
        .force_en(s1_f), .force_val(s1_fv),
        .next_valid(), .out_valid(out_valid), .y(y));
endmodule

// ---------------------------------------------------------------------------
// SPU_F16_ToF32: f16 -> f32, exact.  Latency SPU_F16_TOF32_LAT = 1.
// ---------------------------------------------------------------------------
module SPU_F16_ToF32 (
    input  wire        clk,
    input  wire        resetn,
    input  wire        ce,
    input  wire        in_valid,
    input  wire [15:0] h,
    output reg         out_valid,
    output reg  [31:0] y
);
    wire [4:0] eh = h[14:10];
    wire [3:0] h_lz;
    SPU_FP_LZC #(.W(10), .CW(4)) u_lz (.d(h[9:0]), .n(h_lz));
    // subnormal: value = f * 2^-24, MSB at bit (9 - lz)
    wire [9:0] sub_frac = (h[9:0] << h_lz) << 1;
    wire [7:0] sub_exp  = 8'd112 - {4'd0, h_lz};

    always @(posedge clk) begin
        if (!resetn)
            out_valid <= 1'b0;
        else if (ce)
            out_valid <= in_valid;
        if (ce) begin
            if (&eh)
                y <= (|h[9:0]) ? 32'h7FC0_0000 : {h[15], 8'hFF, 23'd0};
            else if (eh == 0)
                y <= (h[9:0] == 0) ? {h[15], 31'd0} : {h[15], sub_exp, sub_frac, 13'd0};
            else
                y <= {h[15], {3'b000, eh} + 8'd112, h[9:0], 13'd0};
        end
    end
endmodule
