/*
 *-----------------------------------------------------------------------------
 * Module      : SPU_Memory
 * Description : SPU FP32 windows of TASK exp1 section 3.1.
 *
 *   region 0 INB  : 4096 x 128-bit, xpm block RAM           0x0040_0000
 *   region 1 OUT  : 4096 x 128-bit, xpm block RAM           0x0041_0000
 *   region 2 ROPE :  128 x 128-bit, register array          0x0042_0000
 *   region 3 MASK :  128 x 128-bit, register array          0x0042_1000
 *   region 4 GELU : 8192 x 128-bit (8 fp16 per word), two   0x0043_0000
 *                   xpm block RAM copies so GEGLU gets four
 *                   lookups per cycle.
 *
 * XCZU9EG has no UltraRAM, so ZCU102 uses block RAM here.  Both ports are
 * read_first on one clock: a read that meets a write of the same address on
 * the other port returns the old word.
 *
 * Host (AXI) side: one write and one read per cycle (on different ports),
 * all regions, only while
 * ctrl_busy = 0.  A write while busy is dropped; a read while busy returns
 * zero data with rd_error = 1.  rd_valid follows rd_en by READ_LAT + 1 cycles
 * for every region, so consecutive reads stay in order.
 *
 * Controller side (meaningful only while ctrl_busy = 1): every read returns
 * data READ_LAT cycles after the request cycle.
 *   INB  port B read                       inb_*
 *   OUT  port A read or write, port B write  outa_*, outb_*
 *   ROPE / MASK one read each               rope_*, mask_*
 *   GELU four reads                         gelu_* (lane k = copy k/2, port k%2)
 *-----------------------------------------------------------------------------
 */

`timescale 1ns/1ps

module SPU_Memory #(
    parameter integer READ_LAT = 3
) (
    input  wire          clk,
    input  wire          resetn,
    input  wire          ctrl_busy,

    input  wire          wr_en,
    input  wire [2:0]    wr_region,
    input  wire [12:0]   wr_index,
    input  wire [127:0]  wr_data,
    input  wire [15:0]   wr_strb,

    input  wire          rd_en,
    input  wire [2:0]    rd_region,
    input  wire [12:0]   rd_index,
    output reg  [127:0]  rd_data,
    output reg           rd_valid,
    output reg           rd_error,

    input  wire          inb_en,
    input  wire [11:0]   inb_idx,
    output wire [127:0]  inb_data,

    input  wire          outa_en,
    input  wire          outa_we,
    input  wire [11:0]   outa_idx,
    input  wire [15:0]   outa_be,
    input  wire [127:0]  outa_wdata,
    output wire [127:0]  outa_data,

    input  wire          outb_we,
    input  wire [11:0]   outb_idx,
    input  wire [15:0]   outb_be,
    input  wire [127:0]  outb_wdata,

    input  wire          rope_en,
    input  wire [6:0]    rope_idx,
    output wire [127:0]  rope_data,

    input  wire          mask_en,
    input  wire [6:0]    mask_idx,
    output wire [127:0]  mask_data,

    input  wire [3:0]    gelu_en,
    input  wire [4*13-1:0] gelu_idx,
    output wire [4*128-1:0] gelu_data
);

    localparam [2:0] R_INB  = 3'd0;
    localparam [2:0] R_OUT  = 3'd1;
    localparam [2:0] R_ROPE = 3'd2;
    localparam [2:0] R_MASK = 3'd3;
    localparam [2:0] R_GELU = 3'd4;

    // Host accesses are refused while the controller owns the ports.
    wire h_wr = wr_en && !ctrl_busy;
    wire h_rd = rd_en && !ctrl_busy;

    wire [15:0] h_we = h_wr ? wr_strb : 16'd0;

    // ------------------------------------------------------------------
    // INB: port A host write; port B host read (idle) or controller read.
    // ------------------------------------------------------------------
    xpm_memory_tdpram #(
        .ADDR_WIDTH_A(12), .ADDR_WIDTH_B(12),
        .AUTO_SLEEP_TIME(0),
        .BYTE_WRITE_WIDTH_A(8), .BYTE_WRITE_WIDTH_B(8),
        .CASCADE_HEIGHT(0),
        .CLOCKING_MODE("common_clock"),
        .ECC_MODE("no_ecc"),
        .MEMORY_INIT_FILE("none"), .MEMORY_INIT_PARAM("0"),
        .MEMORY_OPTIMIZATION("true"),
        .MEMORY_PRIMITIVE("block"),
        .MEMORY_SIZE(4096*128),
        .MESSAGE_CONTROL(0),
        .READ_DATA_WIDTH_A(128), .READ_DATA_WIDTH_B(128),
        .READ_LATENCY_A(READ_LAT), .READ_LATENCY_B(READ_LAT),
        .READ_RESET_VALUE_A("0"), .READ_RESET_VALUE_B("0"),
        .RST_MODE_A("SYNC"), .RST_MODE_B("SYNC"),
        .SIM_ASSERT_CHK(0),
        .USE_EMBEDDED_CONSTRAINT(0),
        .USE_MEM_INIT(0),
        .WAKEUP_TIME("disable_sleep"),
        .WRITE_DATA_WIDTH_A(128), .WRITE_DATA_WIDTH_B(128),
        .WRITE_MODE_A("read_first"), .WRITE_MODE_B("read_first")
    ) u_inb (
        .clka(clk), .clkb(clk), .rsta(1'b0), .rstb(1'b0), .sleep(1'b0),
        .ena(1'b1), .regcea(1'b1),
        .wea((wr_region == R_INB) ? h_we : 16'd0),
        .addra(wr_index[11:0]),
        .dina(wr_data), .douta(),
        .enb(1'b1), .regceb(1'b1), .web(16'd0),
        .addrb(ctrl_busy ? inb_idx : rd_index[11:0]),
        .dinb(128'd0), .doutb(inb_data),
        .injectsbiterra(1'b0), .injectdbiterra(1'b0),
        .injectsbiterrb(1'b0), .injectdbiterrb(1'b0),
        .sbiterra(), .dbiterra(), .sbiterrb(), .dbiterrb()
    );

    // ------------------------------------------------------------------
    // OUT: port A host read (idle) or controller read/write (busy);
    // port B host write (idle) or controller write (busy).
    // ------------------------------------------------------------------
    wire [15:0]  outa_we_m   = (ctrl_busy && outa_en && outa_we) ? outa_be : 16'd0;
    wire [11:0]  outa_addr_m = ctrl_busy ? outa_idx : rd_index[11:0];
    wire [15:0]  outb_we_m   = ctrl_busy ? (outb_we ? outb_be : 16'd0)
                                         : ((wr_region == R_OUT) ? h_we : 16'd0);
    wire [11:0]  outb_addr_m = ctrl_busy ? outb_idx : wr_index[11:0];
    wire [127:0] outb_din_m  = ctrl_busy ? outb_wdata : wr_data;
    xpm_memory_tdpram #(
        .ADDR_WIDTH_A(12), .ADDR_WIDTH_B(12),
        .AUTO_SLEEP_TIME(0),
        .BYTE_WRITE_WIDTH_A(8), .BYTE_WRITE_WIDTH_B(8),
        .CASCADE_HEIGHT(0),
        .CLOCKING_MODE("common_clock"),
        .ECC_MODE("no_ecc"),
        .MEMORY_INIT_FILE("none"), .MEMORY_INIT_PARAM("0"),
        .MEMORY_OPTIMIZATION("true"),
        .MEMORY_PRIMITIVE("block"),
        .MEMORY_SIZE(4096*128),
        .MESSAGE_CONTROL(0),
        .READ_DATA_WIDTH_A(128), .READ_DATA_WIDTH_B(128),
        .READ_LATENCY_A(READ_LAT), .READ_LATENCY_B(READ_LAT),
        .READ_RESET_VALUE_A("0"), .READ_RESET_VALUE_B("0"),
        .RST_MODE_A("SYNC"), .RST_MODE_B("SYNC"),
        .SIM_ASSERT_CHK(0),
        .USE_EMBEDDED_CONSTRAINT(0),
        .USE_MEM_INIT(0),
        .WAKEUP_TIME("disable_sleep"),
        .WRITE_DATA_WIDTH_A(128), .WRITE_DATA_WIDTH_B(128),
        .WRITE_MODE_A("read_first"), .WRITE_MODE_B("read_first")
    ) u_out (
        .clka(clk), .clkb(clk), .rsta(1'b0), .rstb(1'b0), .sleep(1'b0),
        .ena(1'b1), .regcea(1'b1),
        .wea(outa_we_m), .addra(outa_addr_m), .dina(outa_wdata), .douta(outa_data),
        .enb(1'b1), .regceb(1'b1),
        .web(outb_we_m), .addrb(outb_addr_m),
        .dinb(outb_din_m), .doutb(),
        .injectsbiterra(1'b0), .injectdbiterra(1'b0),
        .injectsbiterrb(1'b0), .injectdbiterrb(1'b0),
        .sbiterra(), .dbiterra(), .sbiterrb(), .dbiterrb()
    );

    // ------------------------------------------------------------------
    // GELU: two copies.  Port A of both copies is written by the host
    // (same data); host reads use copy 0 port B.  While busy, copy k port A
    // serves lane 2k and port B serves lane 2k+1.
    // ------------------------------------------------------------------
    wire [127:0] gelu_douta [0:1];
    wire [127:0] gelu_doutb [0:1];
    genvar gc;
    generate
        for (gc = 0; gc < 2; gc = gc + 1) begin : g_gelu
            wire [12:0] addra_m = ctrl_busy ? gelu_idx[13*(2*gc) +: 13] : wr_index;
            wire [12:0] addrb_m = (ctrl_busy || gc != 0) ? gelu_idx[13*(2*gc+1) +: 13]
                                                         : rd_index;
            xpm_memory_tdpram #(
                .ADDR_WIDTH_A(13), .ADDR_WIDTH_B(13),
                .AUTO_SLEEP_TIME(0),
                .BYTE_WRITE_WIDTH_A(8), .BYTE_WRITE_WIDTH_B(8),
                .CASCADE_HEIGHT(0),
                .CLOCKING_MODE("common_clock"),
                .ECC_MODE("no_ecc"),
                .MEMORY_INIT_FILE("none"), .MEMORY_INIT_PARAM("0"),
                .MEMORY_OPTIMIZATION("true"),
                .MEMORY_PRIMITIVE("block"),
                .MEMORY_SIZE(8192*128),
                .MESSAGE_CONTROL(0),
                .READ_DATA_WIDTH_A(128), .READ_DATA_WIDTH_B(128),
                .READ_LATENCY_A(READ_LAT), .READ_LATENCY_B(READ_LAT),
                .READ_RESET_VALUE_A("0"), .READ_RESET_VALUE_B("0"),
                .RST_MODE_A("SYNC"), .RST_MODE_B("SYNC"),
                .SIM_ASSERT_CHK(0),
                .USE_EMBEDDED_CONSTRAINT(0),
                .USE_MEM_INIT(0),
                .WAKEUP_TIME("disable_sleep"),
                .WRITE_DATA_WIDTH_A(128), .WRITE_DATA_WIDTH_B(128),
                .WRITE_MODE_A("read_first"), .WRITE_MODE_B("read_first")
            ) u_gelu (
                .clka(clk), .clkb(clk), .rsta(1'b0), .rstb(1'b0), .sleep(1'b0),
                .ena(1'b1), .regcea(1'b1),
                .wea((!ctrl_busy && (wr_region == R_GELU)) ? h_we : 16'd0),
                .addra(addra_m), .dina(wr_data), .douta(gelu_douta[gc]),
                .enb(1'b1), .regceb(1'b1), .web(16'd0),
                .addrb(addrb_m),
                .dinb(128'd0), .doutb(gelu_doutb[gc]),
                .injectsbiterra(1'b0), .injectdbiterra(1'b0),
                .injectsbiterrb(1'b0), .injectdbiterrb(1'b0),
                .sbiterra(), .dbiterra(), .sbiterrb(), .dbiterrb()
            );
        end
    endgenerate
    assign gelu_data = {gelu_doutb[1], gelu_douta[1], gelu_doutb[0], gelu_douta[0]};

    // ------------------------------------------------------------------
    // ROPE and MASK: 128 x 128-bit (2 KiB each) LUTRAM, one write (host)
    // and one read (host when idle, controller when busy), READ_LAT read.
    // ------------------------------------------------------------------
    (* ram_style = "distributed" *) reg [127:0] rope_mem [0:127];
    (* ram_style = "distributed" *) reg [127:0] mask_mem [0:127];
    integer bi;
    always @(posedge clk) begin
        if (h_wr && (wr_region == R_ROPE))
            for (bi = 0; bi < 16; bi = bi + 1)
                if (wr_strb[bi]) rope_mem[wr_index[6:0]][8*bi +: 8] <= wr_data[8*bi +: 8];
        if (h_wr && (wr_region == R_MASK))
            for (bi = 0; bi < 16; bi = bi + 1)
                if (wr_strb[bi]) mask_mem[wr_index[6:0]][8*bi +: 8] <= wr_data[8*bi +: 8];
    end
    wire [6:0] rope_ra = ctrl_busy ? rope_idx : rd_index[6:0];
    wire [6:0] mask_ra = ctrl_busy ? mask_idx : rd_index[6:0];
    reg  [127:0] rope_q, mask_q;
    always @(posedge clk) begin
        rope_q <= rope_mem[rope_ra];
        mask_q <= mask_mem[mask_ra];
    end
    SPU_FP_Delay #(.W(256), .D(READ_LAT-1)) u_rm_dly (
        .clk(clk), .ce(1'b1), .d({rope_q, mask_q}), .q({rope_data, mask_data}));

    // ------------------------------------------------------------------
    // Host read return: request tag delayed READ_LAT cycles, then one
    // output register.
    // ------------------------------------------------------------------
    reg [READ_LAT-1:0] rdv_sh;
    reg [READ_LAT-1:0] rde_sh;
    reg [3*READ_LAT-1:0] rdr_sh;
    integer si;
    always @(posedge clk) begin
        if (!resetn) begin
            rdv_sh <= {READ_LAT{1'b0}};
            rde_sh <= {READ_LAT{1'b0}};
            rd_valid <= 1'b0;
            rd_error <= 1'b0;
            rd_data  <= 128'd0;
        end else begin
            rdv_sh[0] <= rd_en;
            rde_sh[0] <= rd_en && ctrl_busy;
            rdr_sh[2:0] <= rd_region;
            for (si = 1; si < READ_LAT; si = si + 1) begin
                rdv_sh[si] <= rdv_sh[si-1];
                rde_sh[si] <= rde_sh[si-1];
                rdr_sh[3*si +: 3] <= rdr_sh[3*(si-1) +: 3];
            end
            rd_valid <= rdv_sh[READ_LAT-1];
            rd_error <= rde_sh[READ_LAT-1];
            if (!rdv_sh[READ_LAT-1] || rde_sh[READ_LAT-1])
                rd_data <= 128'd0;
            else
                case (rdr_sh[3*(READ_LAT-1) +: 3])
                    R_INB:   rd_data <= inb_data;
                    R_OUT:   rd_data <= outa_data;
                    R_ROPE:  rd_data <= rope_data;
                    R_MASK:  rd_data <= mask_data;
                    default: rd_data <= gelu_doutb[0];
                endcase
        end
    end

endmodule
