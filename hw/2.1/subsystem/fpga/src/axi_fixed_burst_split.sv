// Licensed under the Apache-2.0 license

// Splits AXI4 FIXED bursts into single-beat transactions.
//
// A FIXED burst of N beats becomes N single-beat INCR transactions to the same address, issued in
// order. Every beat of the burst is returned upstream as one burst, with the worst write response.
// INCR and WRAP bursts and single-beat transactions pass through combinationally. A single-beat
// FIXED transaction goes downstream as INCR, so no FIXED transaction of any length leaves the
// splitter.
//
// A manager can then reach FIFO registers through an interconnect that does not support FIXED
// bursts (AMD SmartConnect).
//
// Ordering: a FIXED burst starts only when no earlier transaction of the same direction is in
// flight, and later transactions of that direction wait until it completes. Reads and writes are
// independent.
//
// Writes: a write address goes downstream only when the data of the previous one is complete, and
// data moves only after its address. The address of a split beat is sent when its data is valid.
//
// Manager reset: s_rst_n is the reset of the manager, sampled on clk. While it is low the splitter
// forgets every burst in flight and starts no transaction. The transactions already sent downstream
// then complete without the manager: their responses are dropped, and a write address whose data
// is not complete gets the missing beats with no strobe set. New transactions of a direction wait
// until none of these is left.

module axi_fixed_burst_split #(
    parameter int AW = 32,
    parameter int DW = 32,
    parameter int IW = 1,
    parameter int UW = 32
) (
    input  logic            clk,
    input  logic            rst_n,
    input  logic            s_rst_n,

    // Subordinate port: connects to the manager.
    input  logic [IW-1:0]   s_awid,
    input  logic [AW-1:0]   s_awaddr,
    input  logic [7:0]      s_awlen,
    input  logic [2:0]      s_awsize,
    input  logic [1:0]      s_awburst,
    input  logic            s_awlock,
    input  logic [UW-1:0]   s_awuser,
    input  logic            s_awvalid,
    output logic            s_awready,
    input  logic [DW-1:0]   s_wdata,
    input  logic [DW/8-1:0] s_wstrb,
    input  logic            s_wlast,
    input  logic            s_wvalid,
    output logic            s_wready,
    output logic [IW-1:0]   s_bid,
    output logic [1:0]      s_bresp,
    output logic            s_bvalid,
    input  logic            s_bready,
    input  logic [IW-1:0]   s_arid,
    input  logic [AW-1:0]   s_araddr,
    input  logic [7:0]      s_arlen,
    input  logic [2:0]      s_arsize,
    input  logic [1:0]      s_arburst,
    input  logic            s_arlock,
    input  logic [UW-1:0]   s_aruser,
    input  logic            s_arvalid,
    output logic            s_arready,
    output logic [IW-1:0]   s_rid,
    output logic [DW-1:0]   s_rdata,
    output logic [1:0]      s_rresp,
    output logic            s_rlast,
    output logic            s_rvalid,
    input  logic            s_rready,

    // Manager port: connects to the interconnect.
    output logic [IW-1:0]   m_awid,
    output logic [AW-1:0]   m_awaddr,
    output logic [7:0]      m_awlen,
    output logic [2:0]      m_awsize,
    output logic [1:0]      m_awburst,
    output logic            m_awlock,
    output logic [UW-1:0]   m_awuser,
    output logic            m_awvalid,
    input  logic            m_awready,
    output logic [DW-1:0]   m_wdata,
    output logic [DW/8-1:0] m_wstrb,
    output logic            m_wlast,
    output logic            m_wvalid,
    input  logic            m_wready,
    input  logic [IW-1:0]   m_bid,
    input  logic [1:0]      m_bresp,
    input  logic            m_bvalid,
    output logic            m_bready,
    output logic [IW-1:0]   m_arid,
    output logic [AW-1:0]   m_araddr,
    output logic [7:0]      m_arlen,
    output logic [2:0]      m_arsize,
    output logic [1:0]      m_arburst,
    output logic            m_arlock,
    output logic [UW-1:0]   m_aruser,
    output logic            m_arvalid,
    input  logic            m_arready,
    input  logic [IW-1:0]   m_rid,
    input  logic [DW-1:0]   m_rdata,
    input  logic [1:0]      m_rresp,
    input  logic            m_rlast,
    input  logic            m_rvalid,
    output logic            m_rready
);

    localparam logic [1:0] BURST_FIXED = 2'b00;
    localparam logic [1:0] BURST_INCR  = 2'b01;
    localparam logic [1:0] RESP_OKAY   = 2'b00;

    // Width of the counts of transactions in flight downstream. A split burst has up to 256.
    localparam int unsigned DN_W = 9;
    // Pass-through bursts in flight per direction. New pass-through bursts stall at the limit.
    localparam logic [DN_W-1:0] PASS_MAX = 9'd31;

    // ---------------------------------------------------------------------------------------------
    // Read
    // ---------------------------------------------------------------------------------------------
    logic            rd_split;     // A FIXED burst is being split.
    logic            rd_flush;     // Bursts from before a manager reset are completing.
    logic [DN_W-1:0] rd_dn;        // Bursts sent downstream that wait for their last beat.
    logic            rd_ar_pend;   // Split: beats remain to be requested.
    logic [7:0]      rd_ar_left;   // Split: beats to request after the current one.
    logic [7:0]      rd_r_left;    // Split: beats to return after the current one.
    logic [IW-1:0]   rd_id;
    logic [AW-1:0]   rd_addr;
    logic [2:0]      rd_size;
    logic            rd_lock;
    logic [UW-1:0]   rd_user;

    logic s_ar_fixed;
    logic rd_pass_ok;
    logic rd_fixed_hs;
    logic m_ar_hs;
    logic m_r_last_hs;

    assign s_ar_fixed  = (s_arburst == BURST_FIXED) && (s_arlen != 8'd0);
    assign rd_pass_ok  = !rd_flush && !rd_split && !s_ar_fixed && (rd_dn < PASS_MAX);
    assign rd_fixed_hs = !rd_flush && !rd_split && s_ar_fixed && s_arvalid && (rd_dn == '0);
    assign m_ar_hs     = m_arvalid && m_arready;
    assign m_r_last_hs = m_rvalid && m_rready && m_rlast;

    assign s_arready = (rd_flush || rd_split) ? 1'b0 :
                       s_ar_fixed             ? (rd_dn == '0) :
                                                (m_arready && (rd_dn < PASS_MAX));

    assign m_arvalid = rd_split ? rd_ar_pend : (rd_pass_ok && s_arvalid);
    assign m_arid    = rd_split ? rd_id      : s_arid;
    assign m_araddr  = rd_split ? rd_addr    : s_araddr;
    assign m_arlen   = rd_split ? 8'd0       : s_arlen;
    assign m_arsize  = rd_split ? rd_size    : s_arsize;
    assign m_arburst = (rd_split || s_arburst == BURST_FIXED) ? BURST_INCR : s_arburst;
    assign m_arlock  = rd_split ? rd_lock    : s_arlock;
    assign m_aruser  = rd_split ? rd_user    : s_aruser;

    assign s_rvalid = m_rvalid && !rd_flush;
    assign m_rready = s_rready || rd_flush;
    assign s_rdata  = m_rdata;
    assign s_rresp  = m_rresp;
    assign s_rid    = rd_split ? rd_id             : m_rid;
    assign s_rlast  = rd_split ? (rd_r_left == '0) : m_rlast;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_dn    <= '0;
            rd_flush <= 1'b0;
        end else begin
            if (m_ar_hs && !m_r_last_hs) begin
                rd_dn <= rd_dn + 1'b1;
            end else if (!m_ar_hs && m_r_last_hs && (rd_dn != '0)) begin
                rd_dn <= rd_dn - 1'b1;
            end

            if (!s_rst_n) begin
                rd_flush <= 1'b1;
            end else if (rd_dn == '0) begin
                rd_flush <= 1'b0;
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_split   <= 1'b0;
            rd_ar_pend <= 1'b0;
            rd_ar_left <= '0;
            rd_r_left  <= '0;
            rd_id      <= '0;
            rd_addr    <= '0;
            rd_size    <= '0;
            rd_lock    <= 1'b0;
            rd_user    <= '0;
        end else if (!s_rst_n) begin
            rd_split   <= 1'b0;
            rd_ar_pend <= 1'b0;
        end else begin
            if (rd_fixed_hs) begin
                rd_split   <= 1'b1;
                rd_ar_pend <= 1'b1;
                rd_ar_left <= s_arlen;
                rd_r_left  <= s_arlen;
                rd_id      <= s_arid;
                rd_addr    <= s_araddr;
                rd_size    <= s_arsize;
                rd_lock    <= s_arlock;
                rd_user    <= s_aruser;
            end

            if (rd_split) begin
                if (m_ar_hs) begin
                    if (rd_ar_left == '0) begin
                        rd_ar_pend <= 1'b0;
                    end else begin
                        rd_ar_left <= rd_ar_left - 1'b1;
                    end
                end
                if (m_rvalid && m_rready) begin
                    if (rd_r_left == '0) begin
                        rd_split <= 1'b0;
                    end else begin
                        rd_r_left <= rd_r_left - 1'b1;
                    end
                end
            end
        end
    end

    // ---------------------------------------------------------------------------------------------
    // Write
    // ---------------------------------------------------------------------------------------------
    logic            wr_split;     // A FIXED burst is being split.
    logic            wr_flush;     // Bursts from before a manager reset are completing.
    logic [DN_W-1:0] wr_dn;        // Addresses sent downstream that wait for their response.
    logic [8:0]      w_left;       // Data beats still to send for the address sent last.
    logic            wr_issue;     // Split: beats remain to be issued.
    logic [7:0]      wr_left;      // Split: beats to issue after the current one.
    logic [8:0]      wr_b_left;    // Split: responses still to collect.
    logic [1:0]      wr_resp;      // Split: first response that is not OKAY.
    logic [IW-1:0]   wr_id;
    logic [AW-1:0]   wr_addr;
    logic [2:0]      wr_size;
    logic            wr_lock;
    logic [UW-1:0]   wr_user;

    logic s_aw_fixed;
    logic wr_pass_ok;
    logic wr_fixed_hs;
    logic m_aw_hs;
    logic m_w_hs;
    logic m_b_hs;

    assign s_aw_fixed  = (s_awburst == BURST_FIXED) && (s_awlen != 8'd0);
    assign wr_pass_ok  = !wr_flush && !wr_split && !s_aw_fixed && (wr_dn < PASS_MAX) && (w_left == '0);
    assign wr_fixed_hs = !wr_flush && !wr_split && s_aw_fixed && s_awvalid && (wr_dn == '0);
    assign m_aw_hs     = m_awvalid && m_awready;
    assign m_w_hs      = m_wvalid && m_wready;
    assign m_b_hs      = m_bvalid && m_bready;

    assign s_awready = (wr_flush || wr_split) ? 1'b0 :
                       s_aw_fixed             ? (wr_dn == '0) :
                                                (m_awready && (wr_dn < PASS_MAX) && (w_left == '0));

    assign m_awvalid = wr_split ? (wr_issue && (w_left == '0) && s_wvalid) : (wr_pass_ok && s_awvalid);
    assign m_awid    = wr_split ? wr_id      : s_awid;
    assign m_awaddr  = wr_split ? wr_addr    : s_awaddr;
    assign m_awlen   = wr_split ? 8'd0       : s_awlen;
    assign m_awsize  = wr_split ? wr_size    : s_awsize;
    assign m_awburst = (wr_split || s_awburst == BURST_FIXED) ? BURST_INCR : s_awburst;
    assign m_awlock  = wr_split ? wr_lock    : s_awlock;
    assign m_awuser  = wr_split ? wr_user    : s_awuser;

    // During a flush the beats that the manager did not send go out with no strobe set.
    assign m_wvalid = (w_left != '0) && (wr_flush || s_wvalid);
    assign s_wready = (w_left != '0) && !wr_flush && m_wready;
    assign m_wdata  = wr_flush ? '0 : s_wdata;
    assign m_wstrb  = wr_flush ? '0 : s_wstrb;
    assign m_wlast  = wr_flush ? (w_left == 9'd1) :
                      wr_split ? 1'b1 :
                                 s_wlast;

    assign s_bvalid = wr_flush ? 1'b0 :
                      wr_split ? (wr_b_left == '0) :
                                 m_bvalid;
    assign s_bid    = wr_split ? wr_id   : m_bid;
    assign s_bresp  = wr_split ? wr_resp : m_bresp;
    assign m_bready = wr_flush ? 1'b1 :
                      wr_split ? (wr_b_left != '0) :
                                 s_bready;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wr_dn    <= '0;
            w_left   <= '0;
            wr_flush <= 1'b0;
        end else begin
            if (m_aw_hs && !m_b_hs) begin
                wr_dn <= wr_dn + 1'b1;
            end else if (!m_aw_hs && m_b_hs && (wr_dn != '0)) begin
                wr_dn <= wr_dn - 1'b1;
            end

            // An address is sent only when w_left is 0, and data only when it is not.
            if (m_aw_hs) begin
                w_left <= {1'b0, m_awlen} + 9'd1;
            end else if (m_w_hs) begin
                w_left <= w_left - 1'b1;
            end

            if (!s_rst_n) begin
                wr_flush <= 1'b1;
            end else if ((wr_dn == '0) && (w_left == '0)) begin
                wr_flush <= 1'b0;
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wr_split  <= 1'b0;
            wr_issue  <= 1'b0;
            wr_left   <= '0;
            wr_b_left <= '0;
            wr_resp   <= RESP_OKAY;
            wr_id     <= '0;
            wr_addr   <= '0;
            wr_size   <= '0;
            wr_lock   <= 1'b0;
            wr_user   <= '0;
        end else if (!s_rst_n) begin
            wr_split  <= 1'b0;
            wr_issue  <= 1'b0;
            wr_b_left <= '0;
        end else begin
            if (wr_fixed_hs) begin
                wr_split  <= 1'b1;
                wr_issue  <= 1'b1;
                wr_left   <= s_awlen;
                wr_b_left <= {1'b0, s_awlen} + 9'd1;
                wr_resp   <= RESP_OKAY;
                wr_id     <= s_awid;
                wr_addr   <= s_awaddr;
                wr_size   <= s_awsize;
                wr_lock   <= s_awlock;
                wr_user   <= s_awuser;
            end

            if (wr_split) begin
                if (m_w_hs) begin
                    if (wr_left == '0) begin
                        wr_issue <= 1'b0;
                    end else begin
                        wr_left <= wr_left - 1'b1;
                    end
                end
                if (m_b_hs) begin
                    wr_b_left <= wr_b_left - 1'b1;
                    if (wr_resp == RESP_OKAY) wr_resp <= m_bresp;
                end
                if (s_bvalid && s_bready) begin
                    wr_split <= 1'b0;
                end
            end
        end
    end

endmodule
