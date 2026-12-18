// Licensed under the Apache-2.0 license

// The Caliptra DMA's AXI manager through axi_fixed_burst_split to a subordinate that counts a
// FIXED transaction of any length as an error.
`timescale 1ns/1ps

module axi_dma_split_tb;
    localparam logic [31:0] FIFO_OFF = 32'h0000_0F00;
    localparam logic [7:0]  TAG = 8'h33;

    logic clk = 0, rst_n = 0;
    always #10 clk = ~clk;

    logic [15:0] s_awid, s_bid, s_arid, s_rid, m_awid, m_bid, m_arid, m_rid;
    logic [31:0] s_awaddr, s_araddr, s_awuser, s_aruser, s_wdata, s_rdata;
    logic [31:0] m_awaddr, m_araddr, m_awuser, m_aruser, m_wdata, m_rdata;
    logic [7:0]  s_awlen, s_arlen, m_awlen, m_arlen;
    logic [2:0]  s_awsize, s_arsize, m_awsize, m_arsize;
    logic [1:0]  s_awburst, s_arburst, s_bresp, s_rresp, m_awburst, m_arburst, m_bresp, m_rresp;
    logic [3:0]  s_wstrb, m_wstrb;
    logic        s_awlock, s_arlock, s_awvalid, s_awready, s_wlast, s_wvalid, s_wready, s_bvalid, s_bready;
    logic        s_arvalid, s_arready, s_rlast, s_rvalid, s_rready;
    logic        m_awlock, m_arlock, m_awvalid, m_awready, m_wlast, m_wvalid, m_wready, m_bvalid, m_bready;
    logic        m_arvalid, m_arready, m_rlast, m_rvalid, m_rready;

    axi_tb_dma #(.IW(16)) dma (
        .clk, .rst_n,
        .awid(s_awid), .awaddr(s_awaddr), .awlen(s_awlen), .awsize(s_awsize), .awburst(s_awburst),
        .awlock(s_awlock), .awuser(s_awuser), .awvalid(s_awvalid), .awready(s_awready),
        .wdata(s_wdata), .wstrb(s_wstrb), .wlast(s_wlast), .wvalid(s_wvalid), .wready(s_wready),
        .bid(s_bid), .bresp(s_bresp), .bvalid(s_bvalid), .bready(s_bready),
        .arid(s_arid), .araddr(s_araddr), .arlen(s_arlen), .arsize(s_arsize), .arburst(s_arburst),
        .arlock(s_arlock), .aruser(s_aruser), .arvalid(s_arvalid), .arready(s_arready),
        .rid(s_rid), .rdata(s_rdata), .rresp(s_rresp), .rlast(s_rlast), .rvalid(s_rvalid), .rready(s_rready));

    axi_fixed_burst_split #(.AW(32), .DW(32), .IW(16), .UW(32)) dut (.clk, .rst_n, .s_rst_n(rst_n), .*);

    axi_tb_sub #(.AW(32), .DW(32), .IW(16), .UW(32), .TAG(TAG), .NO_FIXED(1'b1), .NAME("sub")) sub (
        .clk, .rst_n,
        .awid(m_awid), .awaddr(m_awaddr), .awlen(m_awlen), .awsize(m_awsize), .awburst(m_awburst),
        .awuser(m_awuser), .awvalid(m_awvalid), .awready(m_awready),
        .wdata(m_wdata), .wstrb(m_wstrb), .wlast(m_wlast), .wvalid(m_wvalid), .wready(m_wready),
        .bid(m_bid), .bresp(m_bresp), .bvalid(m_bvalid), .bready(m_bready),
        .arid(m_arid), .araddr(m_araddr), .arlen(m_arlen), .arsize(m_arsize), .arburst(m_arburst),
        .aruser(m_aruser), .arvalid(m_arvalid), .arready(m_arready),
        .rid(m_rid), .rdata(m_rdata), .rresp(m_rresp), .rlast(m_rlast), .rvalid(m_rvalid), .rready(m_rready));

    int errors = 0;
    task automatic check(input bit ok, input string msg);
        if (!ok) begin $display("ERROR tb: %s", msg); errors++; end
    endtask
    function automatic logic [31:0] mem_word(input int a);
        return {sub.mem[a + 3], sub.mem[a + 2], sub.mem[a + 1], sub.mem[a]};
    endfunction

    logic [31:0] src_words [256];

    initial begin
        repeat (10) @(posedge clk);
        #1 rst_n = 1;
        repeat (10) @(posedge clk);

        // FIFO register to memory.
        dma.xfer(FIFO_OFF, 1, 32'h800, 0, 1024);
        for (int i = 0; i < 256; i++)
            check(mem_word('h800 + 4 * i) == {TAG, 24'(i)}, $sformatf("FIFO to memory word %0d: %h", i, mem_word('h800 + 4 * i)));
        check(sub.pop_count == 256, "FIFO pops after FIFO to memory");

        // Memory to FIFO register.
        dma.xfer(32'h800, 0, FIFO_OFF, 1, 1024);
        check(sub.wr_log.size() == 256, "FIFO pushes after memory to FIFO");
        for (int i = 0; i < 256 && i < sub.wr_log.size(); i++)
            check(sub.wr_log[i] == {TAG, 24'(i)}, $sformatf("memory to FIFO word %0d", i));

        // FIFO register to FIFO register.
        dma.xfer(FIFO_OFF, 1, FIFO_OFF, 1, 512);
        check(sub.wr_log.size() == 384, "FIFO pushes after FIFO to FIFO");
        for (int i = 256; i < 384 && i < sub.wr_log.size(); i++)
            check(sub.wr_log[i] == {TAG, 24'(i)}, $sformatf("FIFO to FIFO word %0d", i));

        // Memory to memory.
        for (int i = 0; i < 256; i++) src_words[i] = mem_word(4 * i);
        dma.xfer(32'h0, 0, 32'h400, 0, 1024);
        for (int i = 0; i < 256; i++)
            check(mem_word('h400 + 4 * i) == src_words[i], $sformatf("memory to memory word %0d", i));

        // Transfers whose last request to the FIFO register is a single beat: 17 words, then 1 word.
        dma.xfer(32'h800, 0, FIFO_OFF, 1, 68);
        dma.xfer(32'h800, 0, FIFO_OFF, 1, 4);
        check(sub.wr_log.size() == 402, "FIFO pushes after single-beat writes");
        for (int i = 384; i < 402 && i < sub.wr_log.size(); i++)
            check(sub.wr_log[i] == {TAG, 24'(i == 401 ? 0 : i - 384)}, $sformatf("single-beat write word %0d", i));
        dma.xfer(FIFO_OFF, 1, 32'hC00, 0, 68);
        for (int i = 0; i < 17; i++)
            check(mem_word('hC00 + 4 * i) == {TAG, 24'(384 + i)}, $sformatf("single-beat read word %0d", i));
        dma.xfer(FIFO_OFF, 1, 32'hC00, 0, 4);
        check(mem_word('hC00) == {TAG, 24'd401}, "single-word FIFO read");
        check(sub.pop_count == 402, "FIFO pops after single-beat reads");

        repeat (20) @(posedge clk);
        check(sub.fixed_rd_bursts == 0 && sub.fixed_wr_bursts == 0, "the subordinate saw a FIXED burst");
        check(sub.last_aruser == 32'hD3A0_0001 && sub.last_awuser == 32'hD3A0_0001, "AxUSER");
        errors += dma.errors + sub.errors;
        $display("bursts: dma rd=%0d wr=%0d, subordinate ar=%0d aw=%0d", dma.rd_reqs, dma.wr_reqs, sub.ar_count, sub.aw_count);
        if (errors == 0) $display("PASS"); else $display("FAIL: %0d errors", errors);
        $finish;
    end

    initial begin
        #100_000_000;
        $display("FAIL: timeout");
        $finish;
    end
endmodule
