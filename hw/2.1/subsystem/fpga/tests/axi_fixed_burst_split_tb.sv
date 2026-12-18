// Licensed under the Apache-2.0 license

// Manager -> axi_fixed_burst_split -> subordinate that counts FIXED transactions as errors.
module axi_fixed_burst_split_tb;
    localparam int AW = 32, DW = 32, IW = 4, UW = 32;
    localparam logic [7:0] TAG = 8'hA7;
    localparam logic [31:0] FIFO = 32'h0000_0F00;

    logic clk = 0, rst_n = 0;
    logic s_rst_n = 1;          // Reset of the manager.
    always #5 clk = ~clk;

    logic [IW-1:0] s_awid, s_bid, s_arid, s_rid, m_awid, m_bid, m_arid, m_rid;
    logic [AW-1:0] s_awaddr, s_araddr, m_awaddr, m_araddr;
    logic [7:0] s_awlen, s_arlen, m_awlen, m_arlen;
    logic [2:0] s_awsize, s_arsize, m_awsize, m_arsize;
    logic [1:0] s_awburst, s_arburst, m_awburst, m_arburst, s_bresp, s_rresp, m_bresp, m_rresp;
    logic s_awlock, s_arlock, m_awlock, m_arlock;
    logic [UW-1:0] s_awuser, s_aruser, m_awuser, m_aruser;
    logic s_awvalid, s_awready, s_wvalid, s_wready, s_wlast, s_bvalid, s_bready;
    logic s_arvalid, s_arready, s_rvalid, s_rready, s_rlast;
    logic m_awvalid, m_awready, m_wvalid, m_wready, m_wlast, m_bvalid, m_bready;
    logic m_arvalid, m_arready, m_rvalid, m_rready, m_rlast;
    logic [DW-1:0] s_wdata, s_rdata, m_wdata, m_rdata;
    logic [DW/8-1:0] s_wstrb, m_wstrb;

    axi_tb_mgr #(.AW(AW), .DW(DW), .IW(IW), .UW(UW), .NAME("mgr")) u_mgr (
        .clk, .rst_n,
        .awid(s_awid), .awaddr(s_awaddr), .awlen(s_awlen), .awsize(s_awsize), .awburst(s_awburst),
        .awlock(s_awlock), .awuser(s_awuser), .awvalid(s_awvalid), .awready(s_awready),
        .wdata(s_wdata), .wstrb(s_wstrb), .wlast(s_wlast), .wvalid(s_wvalid), .wready(s_wready),
        .bid(s_bid), .bresp(s_bresp), .bvalid(s_bvalid), .bready(s_bready),
        .arid(s_arid), .araddr(s_araddr), .arlen(s_arlen), .arsize(s_arsize), .arburst(s_arburst),
        .arlock(s_arlock), .aruser(s_aruser), .arvalid(s_arvalid), .arready(s_arready),
        .rid(s_rid), .rdata(s_rdata), .rresp(s_rresp), .rlast(s_rlast), .rvalid(s_rvalid), .rready(s_rready));

    axi_fixed_burst_split #(.AW(AW), .DW(DW), .IW(IW), .UW(UW)) dut (.*);

    axi_tb_sub #(.AW(AW), .DW(DW), .IW(IW), .UW(UW), .TAG(TAG), .NO_FIXED(1'b1), .NAME("sub")) u_sub (
        .clk, .rst_n,
        .awid(m_awid), .awaddr(m_awaddr), .awlen(m_awlen), .awsize(m_awsize), .awburst(m_awburst),
        .awuser(m_awuser), .awvalid(m_awvalid), .awready(m_awready),
        .wdata(m_wdata), .wstrb(m_wstrb), .wlast(m_wlast), .wvalid(m_wvalid), .wready(m_wready),
        .bid(m_bid), .bresp(m_bresp), .bvalid(m_bvalid), .bready(m_bready),
        .arid(m_arid), .araddr(m_araddr), .arlen(m_arlen), .arsize(m_arsize), .arburst(m_arburst),
        .aruser(m_aruser), .arvalid(m_arvalid), .arready(m_arready),
        .rid(m_rid), .rdata(m_rdata), .rresp(m_rresp), .rlast(m_rlast), .rvalid(m_rvalid), .rready(m_rready));

    localparam int SCRATCH = 32'hE00;   // Memory that the interrupted INCR writes go to.

    int errors = 0;
    int exp_pop = 0;            // Next FIFO read value.
    logic [31:0] exp_push [$];  // Words written to the FIFO register.
    logic [7:0] shadow [4096];

    // After a manager reset, the bursts from before it still pop and push the FIFO register. The
    // splitter starts the manager's next read and write when they are done, and the counts of the
    // subordinate at that time are the new expectation.
    bit resync_rd = 0, resync_wr = 0;
    always @(posedge clk) begin
        if (resync_rd && s_arvalid && s_arready) begin exp_pop = u_sub.pop_count; resync_rd = 0; end
        if (resync_wr && s_awvalid && s_awready) begin exp_push = u_sub.wr_log; resync_wr = 0; end
    end

    // How often the manager reset cases occurred.
    int cov_rd_dropped = 0;     // Read beats from before a reset dropped.
    int cov_wr_dropped = 0;     // Write responses from before a reset dropped.
    int cov_w_filled = 0;       // Data beats sent for the manager after a reset.
    int cov_ar_waited = 0;      // Cycles a new read waited for the old ones.
    int cov_aw_waited = 0;      // Cycles a new write waited for the old ones.
    always @(posedge clk) begin
        if (dut.rd_flush && m_rvalid && m_rready) cov_rd_dropped++;
        if (dut.wr_flush && m_bvalid && m_bready) cov_wr_dropped++;
        if (dut.wr_flush && m_wvalid && m_wready) cov_w_filled++;
        if (dut.rd_flush && s_rst_n && s_arvalid) cov_ar_waited++;
        if (dut.wr_flush && s_rst_n && s_awvalid) cov_aw_waited++;
    end

    function automatic logic [7:0] init_byte(input int a);
        return TAG ^ 8'(a) ^ 8'(a >> 8) ^ 8'h5a;
    endfunction

    task automatic check(input bit ok, input string msg);
        if (!ok) begin $display("ERROR tb: %s", msg); errors++; end
    endtask

    task automatic fifo_read(input int len, input logic [1:0] burst);
        u_mgr.rd(FIFO, len, 2, burst, IW'($urandom), 32'hC0DE_0000 + 32'(len));
        for (int i = 0; i <= len; i++) begin
            check(u_mgr.rbuf[i] == {TAG, 24'(exp_pop)},
                  $sformatf("fifo read beat %0d: got %h, expected %h", i, u_mgr.rbuf[i], {TAG, 24'(exp_pop)}));
            exp_pop++;
        end
        check(u_sub.last_aruser == 32'hC0DE_0000 + 32'(len), "ARUSER not propagated");
        check(u_mgr.rd_resp == 2'b00, "fifo read response");
    endtask

    task automatic fifo_write(input int len, input logic [1:0] burst);
        for (int i = 0; i <= len; i++) begin
            u_mgr.wbuf[i] = $urandom;
            u_mgr.sbuf[i] = 4'hf;
        end
        u_mgr.wr(FIFO, len, 2, burst, IW'($urandom), 32'hBEEF_0000 + 32'(len));
        for (int i = 0; i <= len; i++) exp_push.push_back(u_mgr.wbuf[i]);
        check(u_mgr.wr_resp == 2'b00, "fifo write response");
        check(u_sub.last_awuser == 32'hBEEF_0000 + 32'(len), "AWUSER not propagated");
    endtask

    task automatic mem_write(input int addr, input int len);
        for (int i = 0; i <= len; i++) begin
            u_mgr.wbuf[i] = $urandom;
            u_mgr.sbuf[i] = 4'hf;
            for (int b = 0; b < 4; b++) shadow[addr + 4*i + b] = u_mgr.wbuf[i][8*b +: 8];
        end
        u_mgr.wr(32'(addr), len, 2, 2'b01, IW'($urandom), 32'h1);
        check(u_mgr.wr_resp == 2'b00, "mem write response");
    endtask

    task automatic mem_read(input int addr, input int len);
        logic [31:0] e;
        u_mgr.rd(32'(addr), len, 2, 2'b01, IW'($urandom), 32'h2);
        for (int i = 0; i <= len; i++) begin
            for (int b = 0; b < 4; b++) e[8*b +: 8] = shadow[addr + 4*i + b];
            check(u_mgr.rbuf[i] == e, $sformatf("mem read %h beat %0d: got %h, expected %h", addr, i, u_mgr.rbuf[i], e));
        end
    endtask

    task automatic random_reads(input int n);
        int sel;
        for (int k = 0; k < n; k++) begin
            sel = $urandom_range(3);
            case (sel)
                0: fifo_read($urandom_range(15), 2'b00);
                1: fifo_read(0, $urandom_range(1) ? 2'b00 : 2'b01);
                2: mem_read(4 * $urandom_range(200), $urandom_range(15));
                3: mem_read(4 * $urandom_range(255), 0);
            endcase
        end
    endtask

    task automatic random_writes(input int n);
        int sel;
        for (int k = 0; k < n; k++) begin
            sel = $urandom_range(3);
            case (sel)
                0: fifo_write($urandom_range(15), 2'b00);
                1: fifo_write(0, $urandom_range(1) ? 2'b00 : 2'b01);
                2: mem_write(32'h400 + 4 * $urandom_range(200), $urandom_range(15));
                3: mem_write(32'h400 + 4 * $urandom_range(600), 0);
            endcase
        end
    endtask

    // Resets the manager while a burst of 16 beats is in flight, after `beats` data beats. The
    // subordinate answers `lat` cycles late, so the burst is still open downstream when the reset
    // ends and the manager starts its next transactions.
    task automatic manager_reset_mid_burst(input bit write, input bit fixed, input int beats, input int lat);
        int seen;
        u_sub.latency = lat;
        fork
            begin
                if (write) begin
                    for (int i = 0; i < 16; i++) begin u_mgr.wbuf[i] = $urandom; u_mgr.sbuf[i] = 4'hf; end
                    u_mgr.wr(fixed ? FIFO : SCRATCH, 15, 2, fixed ? 2'b00 : 2'b01, '0, '0);
                end else begin
                    u_mgr.rd(fixed ? FIFO : 32'h100, 15, 2, fixed ? 2'b00 : 2'b01, '0, '0);
                end
            end
            begin
                seen = 0;
                while (seen < beats) begin
                    @(posedge clk);
                    if (write ? (s_wvalid && s_wready) : (s_rvalid && s_rready)) seen++;
                end
                // With no data beat to wait for, the reset comes right after the address.
                if (beats == 0) do @(posedge clk); while (!(write ? (s_awvalid && s_awready) : (s_arvalid && s_arready)));
            end
        join_any
        disable fork;
        #1;
        s_rst_n = 0;
        u_mgr.arvalid = 0; u_mgr.rready = 0; u_mgr.awvalid = 0; u_mgr.wvalid = 0; u_mgr.bready = 0;
        resync_rd = 1; resync_wr = 1;
        repeat (3) @(posedge clk);
        #1 s_rst_n = 1;
    endtask

    initial begin
        for (int i = 0; i < 4096; i++) shadow[i] = init_byte(i);
        repeat (5) @(posedge clk);
        rst_n = 1;
        repeat (2) @(posedge clk);

        // Directed.
        mem_read(0, 7);
        mem_write(32'h40, 7);
        mem_read(32'h40, 7);
        fifo_read(15, 2'b00);
        fifo_write(15, 2'b00);
        fifo_read(1, 2'b00);
        fifo_write(1, 2'b00);
        fifo_read(0, 2'b00);
        fifo_write(0, 2'b00);
        check(u_sub.fixed_rd_bursts == 0 && u_sub.fixed_wr_bursts == 0, "FIXED burst reached the subordinate");

        // Reads and writes at the same time, as the Caliptra DMA does. Memory reads stay below
        // 0x400 and memory writes above it, so the expected read data does not depend on order.
        fork
            random_reads(1500);
            random_writes(1500);
        join

        // The manager is reset in the middle of a burst and runs again at once: FIXED and INCR
        // bursts, reads and writes, with the reset after 0 to 14 data beats and the subordinate
        // answering in step, after the reset, or long after it.
        for (int n = 0; n < 96; n++) begin
            manager_reset_mid_burst(n[0], n[1], (n * 5) % 15, (n % 3 == 0) ? 0 : (n % 3 == 1) ? 8 : 40);
            if (n[2]) begin
                fifo_read(15, 2'b00);
                fifo_write(15, 2'b00);
            end else begin
                fifo_write(15, 2'b00);
                fifo_read(15, 2'b00);
            end
            mem_read(32'h80, 7);
            mem_write(32'h440 + 16 * n, 7);
            u_sub.latency = 0;
        end
        repeat (4) @(posedge clk);
        check(!s_rvalid && !s_bvalid && !m_arvalid && !m_awvalid && !m_wvalid, "not idle at the end");

        for (int a = 32'h400; a < 32'hE00; a += 64) mem_read(a, 15);
        repeat (20) @(posedge clk);
        check(exp_push.size() == u_sub.wr_log.size(),
              $sformatf("FIFO push count %0d, expected %0d", u_sub.wr_log.size(), exp_push.size()));
        for (int i = 0; i < exp_push.size() && i < u_sub.wr_log.size(); i++) begin
            check(exp_push[i] == u_sub.wr_log[i], $sformatf("FIFO push %0d: got %h, expected %h", i, u_sub.wr_log[i], exp_push[i]));
        end
        check(u_sub.pop_count == exp_pop, "FIFO pop count");
        for (int i = 0; i < 4096; i++) begin
            if (i < SCRATCH || i > 32'hF03) check(u_sub.mem[i] == shadow[i], $sformatf("mem[%h] mismatch", i));
        end
        check(cov_rd_dropped > 0 && cov_wr_dropped > 0 && cov_w_filled > 0 && cov_ar_waited > 0 && cov_aw_waited > 0,
              "a manager reset case did not occur");
        errors += u_mgr.errors + u_sub.errors;
        $display("after resets: read beats dropped=%0d write responses dropped=%0d data beats filled=%0d read wait=%0d write wait=%0d",
                 cov_rd_dropped, cov_wr_dropped, cov_w_filled, cov_ar_waited, cov_aw_waited);
        $display("reads=%0d writes=%0d sub_ar=%0d sub_aw=%0d fifo_pops=%0d fifo_pushes=%0d fixed_bursts_at_sub=%0d",
                 u_mgr.rd_count, u_mgr.wr_count, u_sub.ar_count, u_sub.aw_count, u_sub.pop_count,
                 u_sub.wr_log.size(), u_sub.fixed_rd_bursts + u_sub.fixed_wr_bursts);
        if (errors == 0) $display("PASS"); else $display("FAIL: %0d errors", errors);
        $finish;
    end

    initial begin
        #200_000_000;
        $display("FAIL: timeout");
        $finish;
    end
endmodule
