// Licensed under the Apache-2.0 license

module ulpi_host_command_tb;
    logic clk = 0;
    logic rst_n = 0;
    logic awvalid = 0, wvalid = 0, arvalid = 0;
    logic [11:0] awaddr = 0, araddr = 0;
    logic [31:0] wdata = 0;
    wire awready, wready, bvalid, arready, rvalid;
    wire [1:0] bresp;
    wire [31:0] rdata;
    int unsigned launches = 0;

    always #5 clk = ~clk;
    caliptra_fpga_ulpi_host dut (
        .clk, .rst_n,
        .s_axil_awvalid(awvalid), .s_axil_awready(awready), .s_axil_awaddr(awaddr),
        .s_axil_wvalid(wvalid), .s_axil_wready(wready), .s_axil_wdata(wdata),
        .s_axil_wstrb(4'hf), .s_axil_bvalid(bvalid), .s_axil_bready(1'b1),
        .s_axil_bresp(bresp),
        .s_axil_arvalid(arvalid), .s_axil_arready(arready), .s_axil_araddr(araddr),
        .s_axil_rvalid(rvalid), .s_axil_rready(1'b1), .s_axil_rdata(rdata),
        .s_axil_rresp(),
        .ulpi_txdata_i(8'd0), .ulpi_txenable_i(1'b0), .ulpi_stp_i(1'b0),
        .ulpi_rxdata_o(), .ulpi_dir_o(), .ulpi_nxt_o(),
        .usb_recovery_payload_available_i(1'b0),
        .usb_recovery_image_activated_i(1'b0)
    );

    always @(posedge clk)
        if (rst_n && dut.hl_state == dut.HL_IDLE && dut.cmd_pending)
            launches <= launches + 1;

    task automatic write_reg(input logic [11:0] address, input logic [31:0] value);
        @(negedge clk);
        awaddr = address; wdata = value; awvalid = 1; wvalid = 1;
        fork
            begin
                do @(posedge clk); while (!awready);
                @(negedge clk);
                awvalid = 0;
            end
            begin
                do @(posedge clk); while (!wready);
                @(negedge clk);
                wvalid = 0;
            end
        join
        wait (bvalid);
        if (bresp != 0) $fatal(1, "AXI write failed");
        @(negedge clk);
    endtask

    task automatic read_reg(input logic [11:0] address, output logic [31:0] value);
        @(negedge clk);
        araddr = address; arvalid = 1;
        do @(posedge clk); while (!arready);
        @(negedge clk);
        arvalid = 0;
        do @(posedge clk); while (!rvalid);
        value = rdata;
        @(negedge clk);
    endtask

    task automatic wait_done;
        logic [31:0] status;
        do read_reg(12'h008, status); while ((status & 3) != 2);
    endtask

    initial begin
        #20000000;
        $fatal(1, "command regression timed out");
    end

    initial begin
        logic [31:0] status;
        repeat (5) @(negedge clk);
        rst_n = 1;
        write_reg(12'h004, 1);
        write_reg(12'h010, 10000);
        write_reg(12'h00c, 5);
        wait_done();
        if (launches != 1) $fatal(1, "idle command did not execute exactly once");

        // Model an already negotiated link; no USB device/Chirp responder is needed.
        force dut.hs_active = 1'b1;
        write_reg(12'h004, 3);
        read_reg(12'h008, status);
        if (status[0]) $fatal(1, "expected an idle observation before SOF");
        wait (dut.hl_state == dut.HL_AUTO_SOF);
        write_reg(12'h00c, 32'h00000704); // IN to address 7.
        if (!dut.cmd_pending || dut.cmd_op != 4 || dut.cmd_addr != 7)
            $fatal(1, "command arriving during automatic SOF was dropped");
        read_reg(12'h008, status);
        if (!status[0] || status[1])
            $fatal(1, "queued command must report BUSY with fresh DONE cleared");
        write_reg(12'h00c, 32'h00000902);
        if (!dut.cmd_pending || dut.cmd_op != 4 || dut.cmd_addr != 7)
            $fatal(1, "second command overwrote occupied pending slot");

        wait (dut.hl_state == dut.HL_XFER_WAIT_RESP);
        write_reg(12'h00c, 5);
        if (dut.cmd_op != 4 || dut.cmd_addr != 7)
            $fatal(1, "command overwrote an active software transaction");
        wait_done();
        // There is no device responder: the accepted IN must reach its own timeout.
        if (!dut.hl_timeout_err || launches != 2)
            $fatal(1, "queued command did not execute exactly once");

        wait (dut.hl_state == dut.HL_AUTO_SOF);
        write_reg(12'h00c, 5);
        if (!dut.cmd_pending) $fatal(1, "expected another queued command");
        write_reg(12'h004, 5); // VBUS + soft reset.
        repeat (10) @(negedge clk);
        read_reg(12'h008, status);
        if (status[1:0] != 0 || dut.cmd_pending || launches != 2)
            $fatal(1, "soft reset did not discard the pending command");
        release dut.hs_active;
        write_reg(12'h004, 1);
        write_reg(12'h00c, 5);
        wait_done();
        if (dut.hl_timeout_err || launches != 3)
            $fatal(1, "idle command after reset did not complete");
        $display("PASS: SOF queue, fresh completion, overwrite protection and reset");
        $finish;
    end
endmodule
