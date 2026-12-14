// Licensed under the Apache-2.0 license

// The AXI manager of the Caliptra DMA (axi_mgr_rd and axi_mgr_wr of caliptra-rtl) with a FIFO
// between its read and write sides, as in axi_dma_ctrl, and a task that runs a transfer.
module axi_tb_dma #(
    parameter int IW = 16,
    parameter int FIFO_DEPTH = 128,    // Words. The DMA FIFO holds 512 bytes.
    parameter string NAME = "dma"
) (
    input  logic          clk,
    input  logic          rst_n,
    output logic [IW-1:0] awid,
    output logic [31:0]   awaddr,
    output logic [7:0]    awlen,
    output logic [2:0]    awsize,
    output logic [1:0]    awburst,
    output logic          awlock,
    output logic [31:0]   awuser,
    output logic          awvalid,
    input  logic          awready,
    output logic [31:0]   wdata,
    output logic [3:0]    wstrb,
    output logic          wlast,
    output logic          wvalid,
    input  logic          wready,
    input  logic [IW-1:0] bid,
    input  logic [1:0]    bresp,
    input  logic          bvalid,
    output logic          bready,
    output logic [IW-1:0] arid,
    output logic [31:0]   araddr,
    output logic [7:0]    arlen,
    output logic [2:0]    arsize,
    output logic [1:0]    arburst,
    output logic          arlock,
    output logic [31:0]   aruser,
    output logic          arvalid,
    input  logic          arready,
    input  logic [IW-1:0] rid,
    input  logic [31:0]   rdata,
    input  logic [1:0]    rresp,
    input  logic          rlast,
    input  logic          rvalid,
    output logic          rready
);
    localparam logic [31:0] AXUSER = 32'hD3A0_0001;

    axi_if #(.AW(32), .DW(32), .IW(IW), .UW(32)) axi (.clk(clk), .rst_n(rst_n));
    axi_dma_req_if #(.AW(32)) rd_req (.clk(clk), .rst_n(rst_n));
    axi_dma_req_if #(.AW(32)) wr_req (.clk(clk), .rst_n(rst_n));

    assign awid = axi.awid;       assign awaddr = axi.awaddr;   assign awlen = axi.awlen;
    assign awsize = axi.awsize;   assign awburst = axi.awburst; assign awlock = axi.awlock;
    assign awuser = axi.awuser;   assign awvalid = axi.awvalid; assign axi.awready = awready;
    assign wdata = axi.wdata;     assign wstrb = axi.wstrb;     assign wlast = axi.wlast;
    assign wvalid = axi.wvalid;   assign axi.wready = wready;
    assign axi.bid = bid;         assign axi.bresp = bresp;     assign axi.buser = '0;
    assign axi.bvalid = bvalid;   assign bready = axi.bready;
    assign arid = axi.arid;       assign araddr = axi.araddr;   assign arlen = axi.arlen;
    assign arsize = axi.arsize;   assign arburst = axi.arburst; assign arlock = axi.arlock;
    assign aruser = axi.aruser;   assign arvalid = axi.arvalid; assign axi.arready = arready;
    assign axi.rid = rid;         assign axi.rdata = rdata;     assign axi.rresp = rresp;
    assign axi.ruser = '0;        assign axi.rlast = rlast;     assign axi.rvalid = rvalid;
    assign rready = axi.rready;

    logic        rd_valid;
    logic [31:0] rd_data;
    logic        fifo_ready;
    logic        fifo_valid;
    logic [31:0] fifo_head;
    logic        wr_ready;

    axi_mgr_rd #(.AW(32), .DW(32), .UW(32), .IW(IW)) u_rd (
        .clk, .rst_n, .m_axi_if(axi.r_mgr), .req_if(rd_req.snk), .axuser(AXUSER),
        .ready_i(fifo_ready), .valid_o(rd_valid), .data_o(rd_data));
    axi_mgr_wr #(.AW(32), .DW(32), .UW(32), .IW(IW)) u_wr (
        .clk, .rst_n, .m_axi_if(axi.w_mgr), .req_if(wr_req.snk), .axuser(AXUSER),
        .valid_i(fifo_valid), .data_i(fifo_head), .ready_o(wr_ready));

    logic [31:0] fmem [FIFO_DEPTH];
    int wp, rp, count;
    // Beats received from the read side and sent by the write side.
    int rd_got_beats, wr_popped_beats;
    int rd_resps, wr_resps;
    int errors = 0;

    assign fifo_ready = count < FIFO_DEPTH;
    assign fifo_valid = count > 0;
    assign fifo_head  = fmem[rp];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wp <= 0; rp <= 0; count <= 0;
            rd_got_beats <= 0; wr_popped_beats <= 0; rd_resps <= 0; wr_resps <= 0;
        end else begin
            if (rd_valid) begin
                fmem[wp] <= rd_data;
                wp <= (wp + 1) % FIFO_DEPTH;
                rd_got_beats <= rd_got_beats + 1;
            end
            if (fifo_valid && wr_ready) begin
                rp <= (rp + 1) % FIFO_DEPTH;
                wr_popped_beats <= wr_popped_beats + 1;
            end
            count <= count + (rd_valid ? 1 : 0) - ((fifo_valid && wr_ready) ? 1 : 0);
            if (rd_req.resp_valid) begin
                rd_resps <= rd_resps + 1;
                if (rd_req.resp != 2'b00) begin
                    $display("ERROR %s: read response %b", NAME, rd_req.resp); errors++;
                end
            end
            if (wr_req.resp_valid) begin
                wr_resps <= wr_resps + 1;
                if (wr_req.resp != 2'b00) begin
                    $display("ERROR %s: write response %b", NAME, wr_req.resp); errors++;
                end
            end
        end
    end

    // Beats and bursts requested so far.
    int rd_req_beats = 0, wr_req_beats = 0;
    int rd_reqs = 0, wr_reqs = 0;

    initial begin
        rd_req.valid = 0; rd_req.addr = '0; rd_req.byte_len = '0; rd_req.fixed = 0; rd_req.lock = 0;
        wr_req.valid = 0; wr_req.addr = '0; wr_req.byte_len = '0; wr_req.fixed = 0; wr_req.lock = 0;
    end

    // Moves nbytes from src to dst. A fixed address is read or written with FIXED bursts of up to
    // 16 beats, the others with INCR bursts of up to 64 beats, as axi_dma_ctrl does. A read is
    // requested when the FIFO has room for it and a write when the FIFO holds its data.
    task automatic xfer(input logic [31:0] src, input bit src_fixed,
                        input logic [31:0] dst, input bit dst_fixed, input int nbytes);
        int timeout;
        fork
            begin
                int left, n;
                logic [31:0] a;
                left = nbytes / 4;
                a = src;
                while (left > 0) begin
                    n = src_fixed ? 16 : 64;
                    if (n > left) n = left;
                    while (rd_req_beats + n - wr_popped_beats > FIFO_DEPTH) @(posedge clk);
                    #1 rd_req.addr = a; rd_req.byte_len = 12'(n * 4 - 1); rd_req.fixed = src_fixed; rd_req.valid = 1;
                    do @(posedge clk); while (!rd_req.ready);
                    #1 rd_req.valid = 0;
                    rd_req_beats += n; rd_reqs++; left -= n;
                    if (!src_fixed) a += 32'(n * 4);
                end
            end
            begin
                int left, n;
                logic [31:0] a;
                left = nbytes / 4;
                a = dst;
                while (left > 0) begin
                    n = dst_fixed ? 16 : 64;
                    if (n > left) n = left;
                    while (rd_got_beats - wr_req_beats < n) @(posedge clk);
                    #1 wr_req.addr = a; wr_req.byte_len = 12'(n * 4 - 1); wr_req.fixed = dst_fixed; wr_req.valid = 1;
                    do @(posedge clk); while (!wr_req.ready);
                    #1 wr_req.valid = 0;
                    wr_req_beats += n; wr_reqs++; left -= n;
                    if (!dst_fixed) a += 32'(n * 4);
                end
            end
        join
        timeout = 0;
        while (rd_resps != rd_reqs || wr_resps != wr_reqs || wr_popped_beats != wr_req_beats) begin
            @(posedge clk);
            timeout++;
            if (timeout > 200000) begin
                $display("ERROR %s: transfer did not finish: rd %0d/%0d wr %0d/%0d beats %0d/%0d",
                         NAME, rd_resps, rd_reqs, wr_resps, wr_reqs, wr_popped_beats, wr_req_beats);
                errors++;
                break;
            end
        end
    endtask
endmodule
