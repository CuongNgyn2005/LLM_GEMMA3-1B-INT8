/*
 *-----------------------------------------------------------------------------
 * Module      : MY_IP
 * Description : AXI4-Full slave protocol adapter for the INT8 VPU.
 *
 * MY_IP receives the standard AXI4-Full AW, W, B, AR, and R channels from
 * AI_IP_top and converts them into a narrow ordered local request interface for
 * AXI4_Mapping.  It is responsible for AXI handshakes, burst beat counting,
 * INCR-burst address advancement, ID preservation, WSTRB forwarding,
 * RLAST/BVALID generation, and SLVERR propagation when the mapping layer
 * reports an invalid read.
 *
 * This module deliberately does not decode VPU register offsets or tensor
 * memory windows.  Every accepted write beat becomes map_wr_en with address,
 * data, and byte strobes.  Every accepted read beat becomes map_rd_en, then
 * MY_IP waits for map_rd_valid/map_rd_data/map_rd_error before returning the
 * corresponding AXI read response.
 *
 * The implementation keeps ordering simple on each side of the AXI interface:
 * the write side moves data for one burst at a time, with two queued AW commands
 * and four queued B responses so WREADY stays high between bursts, and the read
 * side allows only up to sixteen reserved local read responses within the active
 * burst.
 * Multiple outstanding read transactions are not supported.  This matches the
 * downstream register map and Result BRAM readback path, both of which return
 * read data as ordered local responses.
 *-----------------------------------------------------------------------------
 */

`timescale 1ns/1ps

module MY_IP #(
    parameter integer C_S00_AXI_ID_WIDTH     = 1,
    parameter integer C_S00_AXI_DATA_WIDTH   = 128,
    parameter integer C_S00_AXI_ADDR_WIDTH   = 40,
    parameter integer C_S00_AXI_AWUSER_WIDTH = 1,
    parameter integer C_S00_AXI_ARUSER_WIDTH = 1,
    parameter integer C_S00_AXI_WUSER_WIDTH  = 1,
    parameter integer C_S00_AXI_RUSER_WIDTH  = 1,
    parameter integer C_S00_AXI_BUSER_WIDTH  = 1,
    parameter integer C_S01_AXI_ID_WIDTH     = 1,
    parameter integer C_S01_AXI_DATA_WIDTH   = 128,
    parameter integer C_S01_AXI_ADDR_WIDTH   = 40,
    parameter integer C_S01_AXI_AWUSER_WIDTH = 1,
    parameter integer C_S01_AXI_ARUSER_WIDTH = 1,
    parameter integer C_S01_AXI_WUSER_WIDTH  = 1,
    parameter integer C_S01_AXI_RUSER_WIDTH  = 1,
    parameter integer C_S01_AXI_BUSER_WIDTH  = 1,

    parameter integer NUM_LANES              = 16,
    parameter integer ACT_WIDTH              = 8,
    parameter integer WEIGHT_WIDTH           = 8,
    parameter integer ACC_WIDTH              = 32,
    parameter integer SCALE_WIDTH            = 16,
    parameter integer SCALE_FRAC_BITS        = 15,
    parameter integer RESULT_FIFO_DEPTH      = 8,
    parameter integer MAX_ROWS               = 256,
    parameter integer MAX_COL_BEATS          = 128,
    parameter integer MAX_GROUP_Q8_BLOCKS    = 64,
    // Unused.  Kept only because the packaged IP declares this parameter.
    parameter integer SPU_STREAM_TEST_STALL_ENABLE = 0
) (
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 s00_axi_aclk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s00_axi:s01_axi, ASSOCIATED_RESET s00_axi_aresetn" *)
    input  wire                                  s00_axi_aclk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 s00_axi_aresetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire                                  s00_axi_aresetn,

    input  wire [C_S00_AXI_ID_WIDTH-1:0]         s00_axi_awid,
    input  wire [C_S00_AXI_ADDR_WIDTH-1:0]       s00_axi_awaddr,
    input  wire [7:0]                            s00_axi_awlen,
    input  wire [2:0]                            s00_axi_awsize,
    input  wire [1:0]                            s00_axi_awburst,
    input  wire                                  s00_axi_awlock,
    input  wire [3:0]                            s00_axi_awcache,
    input  wire [2:0]                            s00_axi_awprot,
    input  wire [3:0]                            s00_axi_awqos,
    input  wire [3:0]                            s00_axi_awregion,
    input  wire [C_S00_AXI_AWUSER_WIDTH-1:0]     s00_axi_awuser,
    input  wire                                  s00_axi_awvalid,
    output wire                                  s00_axi_awready,

    input  wire [C_S00_AXI_DATA_WIDTH-1:0]       s00_axi_wdata,
    input  wire [(C_S00_AXI_DATA_WIDTH/8)-1:0]   s00_axi_wstrb,
    input  wire                                  s00_axi_wlast,
    input  wire [C_S00_AXI_WUSER_WIDTH-1:0]      s00_axi_wuser,
    input  wire                                  s00_axi_wvalid,
    output wire                                  s00_axi_wready,

    output wire [C_S00_AXI_ID_WIDTH-1:0]         s00_axi_bid,
    output wire [1:0]                            s00_axi_bresp,
    output wire [C_S00_AXI_BUSER_WIDTH-1:0]      s00_axi_buser,
    output wire                                  s00_axi_bvalid,
    input  wire                                  s00_axi_bready,

    input  wire [C_S00_AXI_ID_WIDTH-1:0]         s00_axi_arid,
    input  wire [C_S00_AXI_ADDR_WIDTH-1:0]       s00_axi_araddr,
    input  wire [7:0]                            s00_axi_arlen,
    input  wire [2:0]                            s00_axi_arsize,
    input  wire [1:0]                            s00_axi_arburst,
    input  wire                                  s00_axi_arlock,
    input  wire [3:0]                            s00_axi_arcache,
    input  wire [2:0]                            s00_axi_arprot,
    input  wire [3:0]                            s00_axi_arqos,
    input  wire [3:0]                            s00_axi_arregion,
    input  wire [C_S00_AXI_ARUSER_WIDTH-1:0]     s00_axi_aruser,
    input  wire                                  s00_axi_arvalid,
    output wire                                  s00_axi_arready,

    output wire [C_S00_AXI_ID_WIDTH-1:0]         s00_axi_rid,
    output wire [C_S00_AXI_DATA_WIDTH-1:0]       s00_axi_rdata,
    output wire [1:0]                            s00_axi_rresp,
    output wire                                  s00_axi_rlast,
    output wire [C_S00_AXI_RUSER_WIDTH-1:0]      s00_axi_ruser,
    output wire                                  s00_axi_rvalid,
    input  wire                                  s00_axi_rready,

    // s01_axi: write-only weight port (compact ODD row pairs).  Reads return
    // SLVERR.  Same clock and reset as s00_axi.
    input  wire [C_S01_AXI_ID_WIDTH-1:0]         s01_axi_awid,
    input  wire [C_S01_AXI_ADDR_WIDTH-1:0]       s01_axi_awaddr,
    input  wire [7:0]                            s01_axi_awlen,
    input  wire [2:0]                            s01_axi_awsize,
    input  wire [1:0]                            s01_axi_awburst,
    input  wire                                  s01_axi_awlock,
    input  wire [3:0]                            s01_axi_awcache,
    input  wire [2:0]                            s01_axi_awprot,
    input  wire [3:0]                            s01_axi_awqos,
    input  wire [3:0]                            s01_axi_awregion,
    input  wire [C_S01_AXI_AWUSER_WIDTH-1:0]     s01_axi_awuser,
    input  wire                                  s01_axi_awvalid,
    output wire                                  s01_axi_awready,
    input  wire [C_S01_AXI_DATA_WIDTH-1:0]       s01_axi_wdata,
    input  wire [(C_S01_AXI_DATA_WIDTH/8)-1:0]   s01_axi_wstrb,
    input  wire                                  s01_axi_wlast,
    input  wire [C_S01_AXI_WUSER_WIDTH-1:0]      s01_axi_wuser,
    input  wire                                  s01_axi_wvalid,
    output wire                                  s01_axi_wready,
    output wire [C_S01_AXI_ID_WIDTH-1:0]         s01_axi_bid,
    output wire [1:0]                            s01_axi_bresp,
    output wire [C_S01_AXI_BUSER_WIDTH-1:0]      s01_axi_buser,
    output wire                                  s01_axi_bvalid,
    input  wire                                  s01_axi_bready,
    input  wire [C_S01_AXI_ID_WIDTH-1:0]         s01_axi_arid,
    input  wire [C_S01_AXI_ADDR_WIDTH-1:0]       s01_axi_araddr,
    input  wire [7:0]                            s01_axi_arlen,
    input  wire [2:0]                            s01_axi_arsize,
    input  wire [1:0]                            s01_axi_arburst,
    input  wire                                  s01_axi_arlock,
    input  wire [3:0]                            s01_axi_arcache,
    input  wire [2:0]                            s01_axi_arprot,
    input  wire [3:0]                            s01_axi_arqos,
    input  wire [3:0]                            s01_axi_arregion,
    input  wire [C_S01_AXI_ARUSER_WIDTH-1:0]     s01_axi_aruser,
    input  wire                                  s01_axi_arvalid,
    output wire                                  s01_axi_arready,
    output wire [C_S01_AXI_ID_WIDTH-1:0]         s01_axi_rid,
    output wire [C_S01_AXI_DATA_WIDTH-1:0]       s01_axi_rdata,
    output wire [1:0]                            s01_axi_rresp,
    output wire                                  s01_axi_rlast,
    output wire [C_S01_AXI_RUSER_WIDTH-1:0]      s01_axi_ruser,
    output wire                                  s01_axi_rvalid,
    input  wire                                  s01_axi_rready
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

    // Compute the next beat address from AWSIZE/ARSIZE.  Only INCR bursts
    // advance the address.  Other burst types hold the address constant to
    // avoid generating wrap/fixed behavior that is not used by the current DMA
    // flow.
    function [C_S00_AXI_ADDR_WIDTH-1:0] axi_next_addr;
        input [C_S00_AXI_ADDR_WIDTH-1:0] addr;
        input [2:0] size;
        input [1:0] burst;
        reg [C_S00_AXI_ADDR_WIDTH-1:0] step;
        begin
            step = {{(C_S00_AXI_ADDR_WIDTH-1){1'b0}}, 1'b1} << size;
            if (burst == 2'b01)
                axi_next_addr = addr + step;
            else
                axi_next_addr = addr;
        end
    endfunction

    localparam integer ADDR_LSB = clog2(C_S00_AXI_DATA_WIDTH / 8);
    localparam [2:0] ADDR_LSB_3 = ADDR_LSB;

    // ---------------------------------------------------------------------
    // Write channel
    // ---------------------------------------------------------------------
    // AW commands enter a two-entry queue, or load the active burst directly
    // when the queue is empty.  Each W beat becomes a one-cycle map_wr_en_r
    // pulse carrying the current address, WDATA, and WSTRB.  The next burst is
    // loaded on the clock that accepts the final beat of the previous burst, so
    // WREADY does not drop between bursts.  A burst starts only when its OKAY
    // response is guaranteed a slot in the four-entry B queue.
    reg wr_active_r;
    reg [C_S00_AXI_ADDR_WIDTH-1:0] wr_addr_r;
    reg [7:0] wr_len_r;
    reg [7:0] wr_beat_r;
    reg [2:0] wr_size_r;
    reg [1:0] wr_burst_r;
    reg [C_S00_AXI_ID_WIDTH-1:0] wr_id_r;
    reg wr_done_pending_r;
    reg [C_S00_AXI_ID_WIDTH-1:0] wr_done_id_r;

    reg [C_S00_AXI_ADDR_WIDTH-1:0] awq_addr_r [0:1];
    reg [7:0] awq_len_r [0:1];
    reg [2:0] awq_size_r [0:1];
    reg [1:0] awq_burst_r [0:1];
    reg [C_S00_AXI_ID_WIDTH-1:0] awq_id_r [0:1];
    reg awq_wptr_r;
    reg awq_rptr_r;
    reg [1:0] awq_count_r;

    reg [C_S00_AXI_ID_WIDTH-1:0] bq_id_r [0:3];
    reg [1:0] bq_wptr_r;
    reg [1:0] bq_rptr_r;
    reg [2:0] bq_count_r;

    // A read request is waiting for the write side to drain.
    reg ar_wait_r;
    reg read_active_r;

    reg map_wr_en_r;
    reg [C_S00_AXI_ADDR_WIDTH-1:0] map_wr_addr_r;
    reg [C_S00_AXI_DATA_WIDTH-1:0] map_wr_data_r;
    reg [(C_S00_AXI_DATA_WIDTH/8)-1:0] map_wr_strb_r;

    wire awq_empty = (awq_count_r == 2'd0);
    wire awq_full  = (awq_count_r == 2'd2);
    wire [2:0] b_inflight_w = bq_count_r + {2'b00, wr_active_r} +
                              {2'b00, wr_done_pending_r};

    // Observation alias for testbench debug prints; not a register.
    wire bvalid_r = (bq_count_r != 3'd0);

    assign s00_axi_awready = !awq_full;
    assign s00_axi_wready  = wr_active_r;
    assign s00_axi_bvalid  = bvalid_r;
    assign s00_axi_bresp   = 2'b00;
    assign s00_axi_bid     = bq_id_r[bq_rptr_r];
    assign s00_axi_buser   = {C_S00_AXI_BUSER_WIDTH{1'b0}};

    wire aw_fire = s00_axi_awvalid && s00_axi_awready;
    wire w_fire  = s00_axi_wvalid && s00_axi_wready;
    wire w_done  = w_fire && (s00_axi_wlast || (wr_beat_r == wr_len_r));
    wire b_fire  = s00_axi_bvalid && s00_axi_bready;

    wire wr_start_ok_w    = (!wr_active_r || w_done) && (b_inflight_w <= 3'd3) &&
                            !(ar_wait_r && !read_active_r);
    wire wr_load_queue_w  = wr_start_ok_w && !awq_empty;
    wire wr_load_direct_w = wr_start_ok_w && awq_empty && aw_fire;
    wire awq_push_w       = aw_fire && !wr_load_direct_w;

    integer wq_i;
    always @(posedge s00_axi_aclk) begin
        if (!s00_axi_aresetn) begin
            wr_active_r       <= 1'b0;
            wr_addr_r         <= {C_S00_AXI_ADDR_WIDTH{1'b0}};
            wr_len_r          <= 8'd0;
            wr_beat_r         <= 8'd0;
            wr_size_r         <= ADDR_LSB_3;
            wr_burst_r        <= 2'b01;
            wr_id_r           <= {C_S00_AXI_ID_WIDTH{1'b0}};
            wr_done_pending_r <= 1'b0;
            wr_done_id_r      <= {C_S00_AXI_ID_WIDTH{1'b0}};
            for (wq_i = 0; wq_i < 2; wq_i = wq_i + 1) begin
                awq_addr_r[wq_i]  <= {C_S00_AXI_ADDR_WIDTH{1'b0}};
                awq_len_r[wq_i]   <= 8'd0;
                awq_size_r[wq_i]  <= ADDR_LSB_3;
                awq_burst_r[wq_i] <= 2'b01;
                awq_id_r[wq_i]    <= {C_S00_AXI_ID_WIDTH{1'b0}};
            end
            awq_wptr_r        <= 1'b0;
            awq_rptr_r        <= 1'b0;
            awq_count_r       <= 2'd0;
            for (wq_i = 0; wq_i < 4; wq_i = wq_i + 1)
                bq_id_r[wq_i] <= {C_S00_AXI_ID_WIDTH{1'b0}};
            bq_wptr_r         <= 2'd0;
            bq_rptr_r         <= 2'd0;
            bq_count_r        <= 3'd0;
            ar_wait_r         <= 1'b0;
            map_wr_en_r       <= 1'b0;
            map_wr_addr_r     <= {C_S00_AXI_ADDR_WIDTH{1'b0}};
            map_wr_data_r     <= {C_S00_AXI_DATA_WIDTH{1'b0}};
            map_wr_strb_r     <= {(C_S00_AXI_DATA_WIDTH/8){1'b0}};
        end else begin
            // map_wr_en_r is asserted for exactly one cycle per accepted W
            // beat.  AXI4_Mapping uses the captured address to decide whether
            // this beat targets a register, Activation window, Weight window,
            // or Result window.
            map_wr_en_r <= w_fire;
            if (w_fire) begin
                map_wr_addr_r <= wr_addr_r;
                map_wr_data_r <= s00_axi_wdata;
                map_wr_strb_r <= s00_axi_wstrb;
            end

            if (w_fire) begin
                wr_addr_r <= axi_next_addr(wr_addr_r, wr_size_r, wr_burst_r);
                wr_beat_r <= wr_beat_r + 8'd1;
            end

            if (w_done) begin
                wr_active_r  <= 1'b0;
                wr_done_id_r <= wr_id_r;
            end
            // Follows w_done every clock so back-to-back one-beat bursts each
            // produce a response.
            wr_done_pending_r <= w_done;

            // Must stay after the beat/done updates above: loading the next
            // burst on the final beat overrides them.
            if (wr_load_queue_w) begin
                wr_active_r <= 1'b1;
                wr_addr_r   <= awq_addr_r[awq_rptr_r];
                wr_len_r    <= awq_len_r[awq_rptr_r];
                wr_beat_r   <= 8'd0;
                wr_size_r   <= awq_size_r[awq_rptr_r];
                wr_burst_r  <= awq_burst_r[awq_rptr_r];
                wr_id_r     <= awq_id_r[awq_rptr_r];
            end else if (wr_load_direct_w) begin
                wr_active_r <= 1'b1;
                wr_addr_r   <= s00_axi_awaddr;
                wr_len_r    <= s00_axi_awlen;
                wr_beat_r   <= 8'd0;
                wr_size_r   <= s00_axi_awsize;
                wr_burst_r  <= s00_axi_awburst;
                wr_id_r     <= s00_axi_awid;
            end

            if (awq_push_w) begin
                awq_addr_r[awq_wptr_r]  <= s00_axi_awaddr;
                awq_len_r[awq_wptr_r]   <= s00_axi_awlen;
                awq_size_r[awq_wptr_r]  <= s00_axi_awsize;
                awq_burst_r[awq_wptr_r] <= s00_axi_awburst;
                awq_id_r[awq_wptr_r]    <= s00_axi_awid;
                awq_wptr_r <= awq_wptr_r + 1'b1;
            end
            if (wr_load_queue_w)
                awq_rptr_r <= awq_rptr_r + 1'b1;
            case ({awq_push_w, wr_load_queue_w})
                2'b10: awq_count_r <= awq_count_r + 2'd1;
                2'b01: awq_count_r <= awq_count_r - 2'd1;
                default: ;
            endcase

            if (wr_done_pending_r) begin
                bq_id_r[bq_wptr_r] <= wr_done_id_r;
                bq_wptr_r <= bq_wptr_r + 2'd1;
            end
            if (b_fire)
                bq_rptr_r <= bq_rptr_r + 2'd1;
            case ({wr_done_pending_r, b_fire})
                2'b10: bq_count_r <= bq_count_r + 3'd1;
                2'b01: bq_count_r <= bq_count_r - 3'd1;
                default: ;
            endcase

            ar_wait_r <= s00_axi_arvalid && !s00_axi_arready;
        end
    end

    // ---------------------------------------------------------------------
    // Read channel
    // ---------------------------------------------------------------------
    // Reserve one response slot before issuing each local read. Reservations
    // include reads still in flight, so RREADY may drop for any duration without
    // overflowing the queue. One AXI burst is active at a time.
    localparam integer RD_QUEUE_DEPTH = 16;
    reg [C_S00_AXI_ADDR_WIDTH-1:0] rd_addr_r;
    reg [7:0] rd_len_r;
    reg [8:0] rd_beat_r;
    reg [2:0] rd_size_r;
    reg [1:0] rd_burst_r;
    // Giữ phép tăng địa chỉ độc lập với tín hiệu cho phép đọc đến muộn.
    (* keep = "true" *) wire [C_S00_AXI_ADDR_WIDTH-1:0] rd_next_addr_w =
        axi_next_addr(rd_addr_r, rd_size_r, rd_burst_r);
    reg [C_S00_AXI_ID_WIDTH-1:0] rd_id_r;
    reg [3:0] rd_issue_ptr_r;
    reg [3:0] rd_return_ptr_r;
    reg [3:0] rd_consume_ptr_r;
    reg [4:0] rd_reserved_r;
    reg [4:0] rd_available_r;
    reg [C_S00_AXI_DATA_WIDTH-1:0] rd_data_r [0:RD_QUEUE_DEPTH-1];
    reg [1:0] rd_resp_r [0:RD_QUEUE_DEPTH-1];
    reg rd_last_r [0:RD_QUEUE_DEPTH-1];

    wire [C_S00_AXI_DATA_WIDTH-1:0] map_rd_data;
    wire map_rd_valid;
    wire map_rd_error;
    wire map_rd_ready;
    wire rvalid_r = (rd_available_r != 0);
    wire rd_pending_r = (rd_reserved_r != rd_available_r);
    wire ar_fire = s00_axi_arvalid && s00_axi_arready;
    wire r_fire = rvalid_r && s00_axi_rready;
    wire map_rd_en_r = read_active_r &&
        (rd_beat_r <= {1'b0, rd_len_r}) &&
        (rd_reserved_r < RD_QUEUE_DEPTH) && map_rd_ready;
    wire [C_S00_AXI_ADDR_WIDTH-1:0] map_rd_addr_r = rd_addr_r;

    assign s00_axi_arready = !read_active_r && !wr_active_r &&
                             !wr_done_pending_r && (bq_count_r == 3'd0);
    assign s00_axi_rvalid = rvalid_r;
    assign s00_axi_rlast = rd_last_r[rd_consume_ptr_r];
    assign s00_axi_rresp = rd_resp_r[rd_consume_ptr_r];
    assign s00_axi_rid = rd_id_r;
    assign s00_axi_rdata = rd_data_r[rd_consume_ptr_r];
    assign s00_axi_ruser = {C_S00_AXI_RUSER_WIDTH{1'b0}};

    always @(posedge s00_axi_aclk) begin
        if (!s00_axi_aresetn) begin
            read_active_r <= 1'b0;
            rd_addr_r <= 0;
            rd_len_r <= 0;
            rd_beat_r <= 0;
            rd_size_r <= ADDR_LSB_3;
            rd_burst_r <= 2'b01;
            rd_id_r <= 0;
            rd_issue_ptr_r <= 0;
            rd_return_ptr_r <= 0;
            rd_consume_ptr_r <= 0;
            rd_reserved_r <= 0;
            rd_available_r <= 0;
        end else begin
            if (ar_fire) begin
                read_active_r <= 1'b1;
                rd_addr_r <= s00_axi_araddr;
                rd_len_r <= s00_axi_arlen;
                rd_beat_r <= 0;
                rd_size_r <= s00_axi_arsize;
                rd_burst_r <= s00_axi_arburst;
                rd_id_r <= s00_axi_arid;
            end
            if (map_rd_en_r) begin
                rd_last_r[rd_issue_ptr_r] <= (rd_beat_r == {1'b0, rd_len_r});
                rd_issue_ptr_r <= rd_issue_ptr_r + 1'b1;
                rd_addr_r <= rd_next_addr_w;
                // Nine bits prevent wraparound after the 256th request.
                rd_beat_r <= rd_beat_r + 1'b1;
            end
            if (map_rd_valid) begin
                rd_data_r[rd_return_ptr_r] <= map_rd_data;
                rd_resp_r[rd_return_ptr_r] <= map_rd_error ? 2'b10 : 2'b00;
                rd_return_ptr_r <= rd_return_ptr_r + 1'b1;
            end
            if (r_fire) begin
                rd_consume_ptr_r <= rd_consume_ptr_r + 1'b1;
                if (s00_axi_rlast)
                    read_active_r <= 1'b0;
            end
            case ({map_rd_en_r, r_fire})
                2'b10: rd_reserved_r <= rd_reserved_r + 1'b1;
                2'b01: rd_reserved_r <= rd_reserved_r - 1'b1;
                default: ;
            endcase
            case ({map_rd_valid, r_fire})
                2'b10: rd_available_r <= rd_available_r + 1'b1;
                2'b01: rd_available_r <= rd_available_r - 1'b1;
                default: ;
            endcase
        end
    end
    // Port 2 beats into AXI4_Mapping (see u_weight_port2 below).
    wire                                 p2_wr_en;
    wire [13:0]                          p2_wr_index;
    wire [C_S00_AXI_DATA_WIDTH-1:0]      p2_wr_data;
    wire [(C_S00_AXI_DATA_WIDTH/8)-1:0]  p2_wr_strb;
    wire                                 p2_window_reject;

    // The mapping layer accepts ordered local requests and handles the
    // register map, data windows, GEMV core connection, and read-range errors.
    AXI4_Mapping #(
        .AXI_DATA_WIDTH          (C_S00_AXI_DATA_WIDTH),
        .AXI_ADDR_WIDTH          (C_S00_AXI_ADDR_WIDTH),
        .NUM_LANES               (NUM_LANES),
        .ACT_WIDTH               (ACT_WIDTH),
        .WEIGHT_WIDTH            (WEIGHT_WIDTH),
        .ACC_WIDTH               (ACC_WIDTH),
        .SCALE_WIDTH             (SCALE_WIDTH),
        .SCALE_FRAC_BITS         (SCALE_FRAC_BITS),
        .RESULT_FIFO_DEPTH       (RESULT_FIFO_DEPTH),
        .MAX_ROWS                (MAX_ROWS),
        .MAX_COL_BEATS           (MAX_COL_BEATS),
        .MAX_GROUP_Q8_BLOCKS     (MAX_GROUP_Q8_BLOCKS),
        .SPU_STREAM_TEST_STALL_ENABLE (SPU_STREAM_TEST_STALL_ENABLE)
    ) u_axi4_mapping (
        .clk            (s00_axi_aclk),
        .resetn         (s00_axi_aresetn),
        .map_wr_en      (map_wr_en_r),
        .map_wr_addr    (map_wr_addr_r),
        .map_wr_data    (map_wr_data_r),
        .map_wr_strb    (map_wr_strb_r),
        .map_rd_en      (map_rd_en_r),
        .map_rd_addr    (map_rd_addr_r),
        .map_rd_ready   (map_rd_ready),
        .map_rd_data    (map_rd_data),
        .map_rd_valid   (map_rd_valid),
        .map_rd_error   (map_rd_error),
        .p2_wr_en       (p2_wr_en),
        .p2_wr_index    (p2_wr_index),
        .p2_wr_data     (p2_wr_data),
        .p2_wr_strb     (p2_wr_strb),
        .p2_window_reject (p2_window_reject)
    );

    // Port 2 write-only weight slave on s01_axi.
    AXI_Weight_Port #(
        .ID_WIDTH     (C_S01_AXI_ID_WIDTH),
        .DATA_WIDTH   (C_S01_AXI_DATA_WIDTH),
        .ADDR_WIDTH   (C_S01_AXI_ADDR_WIDTH),
        .BUSER_WIDTH  (C_S01_AXI_BUSER_WIDTH),
        .RUSER_WIDTH  (C_S01_AXI_RUSER_WIDTH)
    ) u_weight_port2 (
        .clk              (s00_axi_aclk),
        .resetn           (s00_axi_aresetn),
        .s_axi_awid        (s01_axi_awid),
        .s_axi_awaddr      (s01_axi_awaddr),
        .s_axi_awlen       (s01_axi_awlen),
        .s_axi_awsize      (s01_axi_awsize),
        .s_axi_awburst     (s01_axi_awburst),
        .s_axi_awlock      (s01_axi_awlock),
        .s_axi_awcache     (s01_axi_awcache),
        .s_axi_awprot      (s01_axi_awprot),
        .s_axi_awqos       (s01_axi_awqos),
        .s_axi_awregion    (s01_axi_awregion),
        .s_axi_awuser      (s01_axi_awuser),
        .s_axi_awvalid     (s01_axi_awvalid),
        .s_axi_awready     (s01_axi_awready),
        .s_axi_wdata       (s01_axi_wdata),
        .s_axi_wstrb       (s01_axi_wstrb),
        .s_axi_wlast       (s01_axi_wlast),
        .s_axi_wuser       (s01_axi_wuser),
        .s_axi_wvalid      (s01_axi_wvalid),
        .s_axi_wready      (s01_axi_wready),
        .s_axi_bid         (s01_axi_bid),
        .s_axi_bresp       (s01_axi_bresp),
        .s_axi_buser       (s01_axi_buser),
        .s_axi_bvalid      (s01_axi_bvalid),
        .s_axi_bready      (s01_axi_bready),
        .s_axi_arid        (s01_axi_arid),
        .s_axi_araddr      (s01_axi_araddr),
        .s_axi_arlen       (s01_axi_arlen),
        .s_axi_arsize      (s01_axi_arsize),
        .s_axi_arburst     (s01_axi_arburst),
        .s_axi_arlock      (s01_axi_arlock),
        .s_axi_arcache     (s01_axi_arcache),
        .s_axi_arprot      (s01_axi_arprot),
        .s_axi_arqos       (s01_axi_arqos),
        .s_axi_arregion    (s01_axi_arregion),
        .s_axi_aruser      (s01_axi_aruser),
        .s_axi_arvalid     (s01_axi_arvalid),
        .s_axi_arready     (s01_axi_arready),
        .s_axi_rid         (s01_axi_rid),
        .s_axi_rdata       (s01_axi_rdata),
        .s_axi_rresp       (s01_axi_rresp),
        .s_axi_rlast       (s01_axi_rlast),
        .s_axi_ruser       (s01_axi_ruser),
        .s_axi_rvalid      (s01_axi_rvalid),
        .s_axi_rready      (s01_axi_rready),
        .p2_wr_en         (p2_wr_en),
        .p2_wr_index      (p2_wr_index),
        .p2_wr_data       (p2_wr_data),
        .p2_wr_strb       (p2_wr_strb),
        .p2_window_reject (p2_window_reject)
    );

endmodule

// ---------------------------------------------------------------------------
// AXI_Weight_Port
// Write-only AXI4 slave for the port 2 weight stream (s01_axi).
// - Accepts INCR/FIXED write bursts with the same AW queue and B queue
//   behaviour as the s00_axi write side.
// - Each accepted W beat inside offset 0x100000-0x13FFFF (address bits 27:0)
//   becomes a one-cycle p2_wr_en pulse with word index = offset[17:4].
//   A beat outside that window is dropped and pulses p2_window_reject.
// - BRESP is always OKAY and is issued after the last W beat of a burst.
// - Every read burst returns arlen+1 beats of zero data with SLVERR and RLAST
//   on the last beat.
// ---------------------------------------------------------------------------
module AXI_Weight_Port #(
    parameter integer ID_WIDTH    = 1,
    parameter integer DATA_WIDTH  = 128,
    parameter integer ADDR_WIDTH  = 40,
    parameter integer BUSER_WIDTH = 1,
    parameter integer RUSER_WIDTH = 1
) (
    input  wire                        clk,
    input  wire                        resetn,
    input  wire [ID_WIDTH-1:0]         s_axi_awid,
    input  wire [ADDR_WIDTH-1:0]       s_axi_awaddr,
    input  wire [7:0]                  s_axi_awlen,
    input  wire [2:0]                  s_axi_awsize,
    input  wire [1:0]                  s_axi_awburst,
    input  wire                        s_axi_awlock,
    input  wire [3:0]                  s_axi_awcache,
    input  wire [2:0]                  s_axi_awprot,
    input  wire [3:0]                  s_axi_awqos,
    input  wire [3:0]                  s_axi_awregion,
    input  wire                        s_axi_awuser,
    input  wire                        s_axi_awvalid,
    output wire                        s_axi_awready,
    input  wire [DATA_WIDTH-1:0]       s_axi_wdata,
    input  wire [(DATA_WIDTH/8)-1:0]   s_axi_wstrb,
    input  wire                        s_axi_wlast,
    input  wire                        s_axi_wuser,
    input  wire                        s_axi_wvalid,
    output wire                        s_axi_wready,
    output wire [ID_WIDTH-1:0]         s_axi_bid,
    output wire [1:0]                  s_axi_bresp,
    output wire [BUSER_WIDTH-1:0]      s_axi_buser,
    output wire                        s_axi_bvalid,
    input  wire                        s_axi_bready,
    input  wire [ID_WIDTH-1:0]         s_axi_arid,
    input  wire [ADDR_WIDTH-1:0]       s_axi_araddr,
    input  wire [7:0]                  s_axi_arlen,
    input  wire [2:0]                  s_axi_arsize,
    input  wire [1:0]                  s_axi_arburst,
    input  wire                        s_axi_arlock,
    input  wire [3:0]                  s_axi_arcache,
    input  wire [2:0]                  s_axi_arprot,
    input  wire [3:0]                  s_axi_arqos,
    input  wire [3:0]                  s_axi_arregion,
    input  wire                        s_axi_aruser,
    input  wire                        s_axi_arvalid,
    output wire                        s_axi_arready,
    output wire [ID_WIDTH-1:0]         s_axi_rid,
    output wire [DATA_WIDTH-1:0]       s_axi_rdata,
    output wire [1:0]                  s_axi_rresp,
    output wire                        s_axi_rlast,
    output wire [RUSER_WIDTH-1:0]      s_axi_ruser,
    output wire                        s_axi_rvalid,
    input  wire                        s_axi_rready,

    output reg                         p2_wr_en,
    output reg  [13:0]                 p2_wr_index,
    output reg  [DATA_WIDTH-1:0]       p2_wr_data,
    output reg  [(DATA_WIDTH/8)-1:0]   p2_wr_strb,
    output reg                         p2_window_reject
);
    function [ADDR_WIDTH-1:0] next_addr;
        input [ADDR_WIDTH-1:0] addr;
        input [2:0] size;
        input [1:0] burst;
        begin
            if (burst == 2'b01)
                next_addr = addr + ({{(ADDR_WIDTH-1){1'b0}}, 1'b1} << size);
            else
                next_addr = addr;
        end
    endfunction

    // ---------------- write side ----------------
    reg                  wr_active_r;
    reg [ADDR_WIDTH-1:0] wr_addr_r;
    reg [7:0]            wr_len_r;
    reg [7:0]            wr_beat_r;
    reg [2:0]            wr_size_r;
    reg [1:0]            wr_burst_r;
    reg [ID_WIDTH-1:0]   wr_id_r;
    reg                  wr_done_pending_r;
    reg [ID_WIDTH-1:0]   wr_done_id_r;

    reg [ADDR_WIDTH-1:0] awq_addr_r  [0:1];
    reg [7:0]            awq_len_r   [0:1];
    reg [2:0]            awq_size_r  [0:1];
    reg [1:0]            awq_burst_r [0:1];
    reg [ID_WIDTH-1:0]   awq_id_r    [0:1];
    reg                  awq_wptr_r;
    reg                  awq_rptr_r;
    reg [1:0]            awq_count_r;

    reg [ID_WIDTH-1:0]   bq_id_r [0:3];
    reg [1:0]            bq_wptr_r;
    reg [1:0]            bq_rptr_r;
    reg [2:0]            bq_count_r;

    wire awq_empty = (awq_count_r == 2'd0);
    wire awq_full  = (awq_count_r == 2'd2);
    wire [2:0] b_inflight_w = bq_count_r + {2'b00, wr_active_r} +
                              {2'b00, wr_done_pending_r};

    assign s_axi_awready = !awq_full;
    assign s_axi_wready  = wr_active_r;
    assign s_axi_bvalid  = (bq_count_r != 3'd0);
    assign s_axi_bresp   = 2'b00;
    assign s_axi_bid     = bq_id_r[bq_rptr_r];
    assign s_axi_buser   = {BUSER_WIDTH{1'b0}};

    wire aw_fire = s_axi_awvalid && s_axi_awready;
    wire w_fire  = s_axi_wvalid && s_axi_wready;
    wire w_done  = w_fire && (s_axi_wlast || (wr_beat_r == wr_len_r));
    wire b_fire  = s_axi_bvalid && s_axi_bready;

    wire wr_start_ok_w    = (!wr_active_r || w_done) && (b_inflight_w <= 3'd3);
    wire wr_load_queue_w  = wr_start_ok_w && !awq_empty;
    wire wr_load_direct_w = wr_start_ok_w && awq_empty && aw_fire;
    wire awq_push_w       = aw_fire && !wr_load_direct_w;

    // Port 2 WEIGHT window: offset 0x100000-0x13FFFF inside the 256 MiB
    // aperture, so the check ignores the aperture base.
    wire wr_in_window = (wr_addr_r[27:18] == 10'd4);

    integer q_i;
    always @(posedge clk) begin
        if (!resetn) begin
            wr_active_r       <= 1'b0;
            wr_addr_r         <= {ADDR_WIDTH{1'b0}};
            wr_len_r          <= 8'd0;
            wr_beat_r         <= 8'd0;
            wr_size_r         <= 3'd4;
            wr_burst_r        <= 2'b01;
            wr_id_r           <= {ID_WIDTH{1'b0}};
            wr_done_pending_r <= 1'b0;
            wr_done_id_r      <= {ID_WIDTH{1'b0}};
            for (q_i = 0; q_i < 2; q_i = q_i + 1) begin
                awq_addr_r[q_i]  <= {ADDR_WIDTH{1'b0}};
                awq_len_r[q_i]   <= 8'd0;
                awq_size_r[q_i]  <= 3'd4;
                awq_burst_r[q_i] <= 2'b01;
                awq_id_r[q_i]    <= {ID_WIDTH{1'b0}};
            end
            awq_wptr_r        <= 1'b0;
            awq_rptr_r        <= 1'b0;
            awq_count_r       <= 2'd0;
            for (q_i = 0; q_i < 4; q_i = q_i + 1)
                bq_id_r[q_i] <= {ID_WIDTH{1'b0}};
            bq_wptr_r         <= 2'd0;
            bq_rptr_r         <= 2'd0;
            bq_count_r        <= 3'd0;
            p2_wr_en          <= 1'b0;
            p2_wr_index       <= 14'd0;
            p2_wr_data        <= {DATA_WIDTH{1'b0}};
            p2_wr_strb        <= {(DATA_WIDTH/8){1'b0}};
            p2_window_reject  <= 1'b0;
        end else begin
            p2_wr_en         <= w_fire && wr_in_window;
            p2_window_reject <= w_fire && !wr_in_window;
            if (w_fire) begin
                p2_wr_index <= wr_addr_r[17:4];
                p2_wr_data  <= s_axi_wdata;
                p2_wr_strb  <= s_axi_wstrb;
                wr_addr_r   <= next_addr(wr_addr_r, wr_size_r, wr_burst_r);
                wr_beat_r   <= wr_beat_r + 8'd1;
            end
            if (w_done) begin
                wr_active_r  <= 1'b0;
                wr_done_id_r <= wr_id_r;
            end
            wr_done_pending_r <= w_done;

            // Must stay after the beat/done updates above.
            if (wr_load_queue_w) begin
                wr_active_r <= 1'b1;
                wr_addr_r   <= awq_addr_r[awq_rptr_r];
                wr_len_r    <= awq_len_r[awq_rptr_r];
                wr_beat_r   <= 8'd0;
                wr_size_r   <= awq_size_r[awq_rptr_r];
                wr_burst_r  <= awq_burst_r[awq_rptr_r];
                wr_id_r     <= awq_id_r[awq_rptr_r];
            end else if (wr_load_direct_w) begin
                wr_active_r <= 1'b1;
                wr_addr_r   <= s_axi_awaddr;
                wr_len_r    <= s_axi_awlen;
                wr_beat_r   <= 8'd0;
                wr_size_r   <= s_axi_awsize;
                wr_burst_r  <= s_axi_awburst;
                wr_id_r     <= s_axi_awid;
            end

            if (awq_push_w) begin
                awq_addr_r[awq_wptr_r]  <= s_axi_awaddr;
                awq_len_r[awq_wptr_r]   <= s_axi_awlen;
                awq_size_r[awq_wptr_r]  <= s_axi_awsize;
                awq_burst_r[awq_wptr_r] <= s_axi_awburst;
                awq_id_r[awq_wptr_r]    <= s_axi_awid;
                awq_wptr_r <= awq_wptr_r + 1'b1;
            end
            if (wr_load_queue_w)
                awq_rptr_r <= awq_rptr_r + 1'b1;
            case ({awq_push_w, wr_load_queue_w})
                2'b10: awq_count_r <= awq_count_r + 2'd1;
                2'b01: awq_count_r <= awq_count_r - 2'd1;
                default: ;
            endcase

            if (wr_done_pending_r) begin
                bq_id_r[bq_wptr_r] <= wr_done_id_r;
                bq_wptr_r <= bq_wptr_r + 2'd1;
            end
            if (b_fire)
                bq_rptr_r <= bq_rptr_r + 2'd1;
            case ({wr_done_pending_r, b_fire})
                2'b10: bq_count_r <= bq_count_r + 3'd1;
                2'b01: bq_count_r <= bq_count_r - 3'd1;
                default: ;
            endcase
        end
    end

    // ---------------- read side: SLVERR ----------------
    reg                rd_active_r;
    reg [ID_WIDTH-1:0] rd_id_r;
    reg [7:0]          rd_left_r;

    assign s_axi_arready = !rd_active_r;
    assign s_axi_rvalid  = rd_active_r;
    assign s_axi_rid     = rd_id_r;
    assign s_axi_rdata   = {DATA_WIDTH{1'b0}};
    assign s_axi_rresp   = 2'b10;
    assign s_axi_rlast   = rd_active_r && (rd_left_r == 8'd0);
    assign s_axi_ruser   = {RUSER_WIDTH{1'b0}};

    always @(posedge clk) begin
        if (!resetn) begin
            rd_active_r <= 1'b0;
            rd_id_r     <= {ID_WIDTH{1'b0}};
            rd_left_r   <= 8'd0;
        end else if (!rd_active_r) begin
            if (s_axi_arvalid) begin
                rd_active_r <= 1'b1;
                rd_id_r     <= s_axi_arid;
                rd_left_r   <= s_axi_arlen;
            end
        end else if (s_axi_rready) begin
            if (rd_left_r == 8'd0)
                rd_active_r <= 1'b0;
            else
                rd_left_r <= rd_left_r - 8'd1;
        end
    end
endmodule
