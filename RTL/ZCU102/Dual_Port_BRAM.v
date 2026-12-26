/*
 *-----------------------------------------------------------------------------
 * Module      : Dual_Port_BRAM
 * Description : Parameterized true dual-port local RAM wrapper.
 *
 * Dual_Port_BRAM is the reusable local memory primitive for activation,
 * weight-bank, and result storage inside the VPU.  It is not an AXI slave; the
 * upstream AXI and mapping logic has already converted bus transactions into
 * BRAM enable, address, write-data, and byte-enable signals.
 *
 * Functional behavior:
 * - Port A and Port B are independent synchronous ports.  The VPU connects all
 *   instances to the same PL clock.
 * - The BRAM branch keeps byte-granular writes, which preserves AXI WSTRB
 *   behavior and allows GEMV to update a single INT32 result lane inside a
 *   128-bit result word.
 * - The USE_URAM branch is for weight storage.  XCZU9EG has no UltraRAM, so on
 *   ZCU102 this branch is block RAM; the parameter keeps its KR260 name so that
 *   the modules above stay identical.  It is an XPM simple dual-port memory:
 *   Port A writes whole 32-bit words from AXI (a word is written only when its
 *   four strobes are all set; DWIDTH must be a multiple of 32), and Port B is
 *   the compute read port.
 * - Reads are synchronous.
 * - OUTPUT_REG optionally adds one registered output stage for timing closure
 *   when a BRAM output drives the GEMV/PMAU pipeline.
 *
 * In the full RTL system, instances of this wrapper hold CPU/DMA-loaded
 * activation and weight data before compute, and store GEMV/PMAU results for
 * CPU/DMA readback.  USE_URAM selects the memory style: 0 is inferred
 * byte-write read-first BRAM, 1 is the XPM simple-dual-port weight memory.
 *-----------------------------------------------------------------------------
 */

`timescale 1ns/1ps

module Dual_Port_BRAM #(
    parameter integer AWIDTH = 8,
    parameter integer DWIDTH = 128,
    parameter integer OUTPUT_REG = 0,
    parameter integer USE_URAM = 0
) (
    input  wire                         clka,
    input  wire                         ena,
    input  wire [(DWIDTH/8)-1:0]        wea,
    input  wire [AWIDTH-1:0]            addra,
    input  wire [DWIDTH-1:0]            dina,
    output wire [DWIDTH-1:0]            douta,

    input  wire                         clkb,
    input  wire                         enb,
    input  wire [(DWIDTH/8)-1:0]        web,
    input  wire [AWIDTH-1:0]            addrb,
    input  wire [DWIDTH-1:0]            dinb,
    output wire [DWIDTH-1:0]            doutb
);

    localparam integer BYTE_COUNT = DWIDTH / 8;
    localparam integer DEPTH      = (1 << AWIDTH);

    generate
        if (USE_URAM != 0) begin : GEN_WEIGHT_RAM
            localparam integer WEIGHT_READ_LATENCY = (OUTPUT_REG != 0) ? 2 : 1;

            // Weight leaves have exactly one writer (A) and one reader (B).
            // P2 selects separate row-parity leaves for the primary and
            // companion rows, so it never needs a second read port on a leaf.
            // Write granularity is one 32-bit word, independent of DWIDTH.
            wire [BYTE_COUNT-1:0] word_wea;
            genvar word_g;
            for (word_g = 0; word_g < DWIDTH/32; word_g = word_g + 1) begin : GEN_WORD_WE
                assign word_wea[4*word_g +: 4] = {4{ena && (&wea[4*word_g +: 4])}};
            end

            xpm_memory_sdpram #(
                .MEMORY_SIZE        (DEPTH * DWIDTH),
                .MEMORY_PRIMITIVE   ("block"),
                .CLOCKING_MODE      ("common_clock"),
                .ECC_MODE           ("no_ecc"),
                .MEMORY_INIT_FILE   ("none"),
                .MEMORY_INIT_PARAM  ("0"),
                .USE_MEM_INIT       (0),
                .WAKEUP_TIME        ("disable_sleep"),
                .AUTO_SLEEP_TIME    (0),
                .MESSAGE_CONTROL    (0),
                .USE_EMBEDDED_CONSTRAINT (0),
                .MEMORY_OPTIMIZATION     ("true"),
                .CASCADE_HEIGHT          (0),
                .SIM_ASSERT_CHK          (0),
                .WRITE_PROTECT           (0),
                .WRITE_DATA_WIDTH_A (DWIDTH),
                .BYTE_WRITE_WIDTH_A (8),
                .ADDR_WIDTH_A       (AWIDTH),
                .ADDR_WIDTH_B       (AWIDTH),
                .RST_MODE_A         ("SYNC"),
                .READ_DATA_WIDTH_B  (DWIDTH),
                .READ_RESET_VALUE_B ("0"),
                .READ_LATENCY_B     (WEIGHT_READ_LATENCY),
                // Port B only reads.  read_first with a common clock returns
                // the old word when a read meets a write of the same address,
                // as the KR260 UltraRAM does.
                .WRITE_MODE_B       ("read_first"),
                .RST_MODE_B         ("SYNC")
            ) u_xpm_weight_ram (
                .sleep          (1'b0),
                .clka           (clka),
                .ena            (ena),
                .wea            (word_wea),
                .addra          (addra),
                .dina           (dina),
                .injectsbiterra (1'b0),
                .injectdbiterra (1'b0),
                .clkb           (clkb),
                .rstb           (1'b0),
                .enb            (enb),
                .regceb         (1'b1),
                .addrb          (addrb),
                .doutb          (doutb),
                .sbiterrb       (),
                .dbiterrb       ()
            );
            assign douta = {DWIDTH{1'b0}};
        end else begin : GEN_BLOCK_RAM
            (* ram_style = "block" *) reg [DWIDTH-1:0] mem [0:DEPTH-1];
            reg [DWIDTH-1:0] douta_mem;
            reg [DWIDTH-1:0] doutb_mem;

            // BRAM instances keep read-first behavior.  Activation and Result
            // memories rely on ordinary byte-enable BRAM semantics.
            integer byte_i_a;
            always @(posedge clka) begin
                if (ena) begin
                    douta_mem <= mem[addra];
                    for (byte_i_a = 0; byte_i_a < BYTE_COUNT; byte_i_a = byte_i_a + 1) begin
                        if (wea[byte_i_a])
                            mem[addra][8*byte_i_a +: 8] <= dina[8*byte_i_a +: 8];
                    end
                end
            end

            integer byte_i_b;
            always @(posedge clkb) begin
                if (enb) begin
                    doutb_mem <= mem[addrb];
                    for (byte_i_b = 0; byte_i_b < BYTE_COUNT; byte_i_b = byte_i_b + 1) begin
                        if (web[byte_i_b])
                            mem[addrb][8*byte_i_b +: 8] <= dinb[8*byte_i_b +: 8];
                    end
                end
            end

            if (OUTPUT_REG != 0) begin : GEN_OUTPUT_REG
                reg [DWIDTH-1:0] douta_reg;
                reg [DWIDTH-1:0] doutb_reg;

                always @(posedge clka)
                    douta_reg <= douta_mem;

                always @(posedge clkb)
                    doutb_reg <= doutb_mem;

                assign douta = douta_reg;
                assign doutb = doutb_reg;
            end else begin : GEN_NO_OUTPUT_REG
                assign douta = douta_mem;
                assign doutb = doutb_mem;
            end
        end
    endgenerate

endmodule
