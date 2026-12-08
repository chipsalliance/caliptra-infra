// Licensed under the Apache-2.0 license

module ulpi_host_command_tb;
    logic clk = 0;
    logic rst_n = 0;
    logic awvalid = 0, wvalid = 0, arvalid = 0;
    logic [11:0] awaddr = 0, araddr = 0;
    logic [31:0] wdata = 0;
    logic [3:0]  wstrb = 4'hf;
    wire awready, wready, bvalid, arready, rvalid;
    wire [1:0] bresp;
    wire [31:0] rdata;
    logic [7:0] ulpi_txdata = 8'd0;
    logic ulpi_txenable = 1'b0;
    logic ulpi_stp = 1'b0;
    wire [7:0] ulpi_rxdata;
    wire ulpi_dir, ulpi_nxt;
    int unsigned launches = 0;

    always #5 clk = ~clk;
    caliptra_fpga_ulpi_host dut (
        .clk, .rst_n,
        .s_axil_awvalid(awvalid), .s_axil_awready(awready), .s_axil_awaddr(awaddr),
        .s_axil_wvalid(wvalid), .s_axil_wready(wready), .s_axil_wdata(wdata),
        .s_axil_wstrb(wstrb), .s_axil_bvalid(bvalid), .s_axil_bready(1'b1),
        .s_axil_bresp(bresp),
        .s_axil_arvalid(arvalid), .s_axil_arready(arready), .s_axil_araddr(araddr),
        .s_axil_rvalid(rvalid), .s_axil_rready(1'b1), .s_axil_rdata(rdata),
        .s_axil_rresp(),
        .ulpi_txdata_i(ulpi_txdata), .ulpi_txenable_i(ulpi_txenable), .ulpi_stp_i(ulpi_stp),
        .ulpi_rxdata_o(ulpi_rxdata), .ulpi_dir_o(ulpi_dir), .ulpi_nxt_o(ulpi_nxt),
        .usb_recovery_payload_available_i(1'b0),
        .usb_recovery_image_activated_i(1'b0)
    );

    always @(posedge clk)
        if (rst_n && dut.hl_state == dut.HL_IDLE && dut.cmd_pending)
            launches <= launches + 1;

    // Independent USB 2.0 CRC-16 (poly 0x8005 reflected = 0xA001, init 0xFFFF, final XOR 0xFFFF).
    function automatic logic [15:0] usb_crc16_byte(input logic [15:0] crc_in, input logic [7:0] data);
        logic [15:0] c = crc_in ^ {8'h00, data};
        for (int b = 0; b < 8; b++) begin
            c = c[0] ? ((c >> 1) ^ 16'hA001) : (c >> 1);
        end
        return c;
    endfunction

    task automatic write_reg_strb(
        input logic [11:0] address,
        input logic [31:0] value,
        input logic [3:0]  strb
    );
        @(negedge clk);
        awaddr = address; wdata = value; wstrb = strb; awvalid = 1; wvalid = 1;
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
        wstrb = 4'hf;
    endtask

    task automatic write_reg(input logic [11:0] address, input logic [31:0] value);
        write_reg_strb(address, value, 4'hf);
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
        // TX_BUF writes must be accepted during autonomous Auto-SOF.
        write_reg(12'h400, 32'hCAFE_F00D);
        begin
            logic [31:0] rb;
            read_reg(12'h400, rb);
            if (rb != 32'hCAFE_F00D)
                $fatal(1, "TX_BUF write during HL_AUTO_SOF was dropped: got 0x%08x", rb);
        end
        wait (dut.hl_state == dut.HL_IDLE);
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

        // --- 512-byte buffer, TX, RX, ZLP and babble tests ---
        begin
            logic [31:0] info, word;
            logic [7:0]  cap_pkt [0:520];
            int          cap_len;
            logic [15:0] crc;

            read_reg(12'h018, info);
            if (info[25:16] != 10'd512)
                $fatal(1, "HOST_XFER_INFO max packet size expected 512, got %0d", info[25:16]);

            // Write 512 bytes with distinct upper/lower 256-byte halves via 0x400..0x5FC
            // and verify partial WSTRB + legacy 0x040..0x07C alias.
            for (int w = 0; w < 128; w++) begin
                automatic logic [31:0] pat = {
                    8'((w*4+3) ^ ((w*4+3) >> 8) ^ 8'h3C),
                    8'((w*4+2) ^ ((w*4+2) >> 8) ^ 8'h3C),
                    8'((w*4+1) ^ ((w*4+1) >> 8) ^ 8'h3C),
                    8'((w*4+0) ^ ((w*4+0) >> 8) ^ 8'h3C)
                };
                write_reg(12'h400 + 12'(w * 4), pat);
            end
            // Partial WSTRB through legacy alias and restore.
            write_reg_strb(12'h040, 32'h0000_EE00, 4'b0010);
            read_reg(12'h400, word);
            if (word[15:8] != 8'hEE || word[7:0] != 8'h3C)
                $fatal(1, "partial WSTRB via legacy TX_BUF alias failed: got 0x%08x", word);
            write_reg_strb(12'h400, {16'h0, 8'(1 ^ 8'h3C), 8'h0}, 4'b0010);

            for (int w = 0; w < 16; w++) begin
                automatic logic [31:0] pat = {
                    8'((w*4+3) ^ ((w*4+3) >> 8) ^ 8'h3C),
                    8'((w*4+2) ^ ((w*4+2) >> 8) ^ 8'h3C),
                    8'((w*4+1) ^ ((w*4+1) >> 8) ^ 8'h3C),
                    8'((w*4+0) ^ ((w*4+0) >> 8) ^ 8'h3C)
                };
                read_reg(12'h040 + 12'(w * 4), word);
                if (word != pat)
                    $fatal(1, "legacy TX_BUF alias mismatch at word %0d: got 0x%08x", w, word);
            end

            // 1. 512-byte OUT transfer with tx_len clamping test (1023 -> 512) and
            //    attempting a TX_BUF write while BUSY (must be ignored so CRC stays valid).
            write_reg(12'h00c, (32'd1023 << 20) | (32'd1 << 16) | (32'd5 << 8) | 32'h0B);
            read_reg(12'h00c, word);
            if (word[29:20] != 10'd512)
                $fatal(1, "HOST_CMD tx_len clamping/readback expected 512, got %0d", word[29:20]);
            // Attempt to corrupt tx_buf[0] while BUSY.
            write_reg(12'h400, 32'hDEAD_BEEF);
            wait (dut.hl_state == dut.HL_XFER_SEND_DATA);
            do @(posedge clk); while (!(ulpi_dir && ulpi_nxt));
            cap_len = 0;
            while (ulpi_dir) begin
                @(posedge clk);
                if (ulpi_dir && ulpi_nxt) begin
                    if (cap_len < 520) cap_pkt[cap_len] = ulpi_rxdata;
                    cap_len++;
                end
            end
            if (cap_len != 515)
                $fatal(1, "512-byte OUT expected 515 wire bytes, got %0d", cap_len);
            if (cap_pkt[0] != 8'h4B)
                $fatal(1, "512-byte OUT expected DATA1 PID 0x4B, got 0x%02x", cap_pkt[0]);
            crc = 16'hffff;
            for (int i = 0; i < 512; i++) begin
                automatic logic [7:0] exp_b = 8'(i ^ (i >> 8) ^ 8'h3C);
                if (cap_pkt[1 + i] != exp_b)
                    $fatal(1, "512-byte OUT payload mismatch at byte %0d: got 0x%02x exp 0x%02x",
                           i, cap_pkt[1 + i], exp_b);
                crc = usb_crc16_byte(crc, cap_pkt[1 + i]);
            end
            crc = ~crc;
            if (cap_pkt[513] != crc[7:0] || cap_pkt[514] != crc[15:8])
                $fatal(1, "512-byte OUT independent CRC16 mismatch: got %02x%02x exp %02x%02x",
                       cap_pkt[513], cap_pkt[514], crc[7:0], crc[15:8]);

            // Device sends ACK (TXCMD 0x42 = PID_ACK) over ULPI.
            wait (dut.hl_state == dut.HL_XFER_WAIT_RESP);
            @(negedge clk);
            ulpi_txenable = 1'b1; ulpi_txdata = 8'h42; ulpi_stp = 1'b0;
            do @(posedge clk); while (!ulpi_nxt);
            @(negedge clk);
            ulpi_txenable = 1'b0; ulpi_txdata = 8'h00; ulpi_stp = 1'b1;
            @(posedge clk);
            @(negedge clk);
            ulpi_stp = 1'b0;
            wait_done();
            read_reg(12'h008, status);
            if (status[2] || status[11:8] != 4'h2)
                $fatal(1, "512-byte OUT did not finish with ACK: status=0x%08x", status);

            // 2. ZLP OUT transfer (tx_len=0, DATA0).
            write_reg(12'h00c, (32'd0 << 20) | (32'd1 << 16) | (32'd5 << 8) | 32'h03);
            wait (dut.hl_state == dut.HL_XFER_SEND_DATA);
            do @(posedge clk); while (!(ulpi_dir && ulpi_nxt));
            cap_len = 0;
            while (ulpi_dir) begin
                @(posedge clk);
                if (ulpi_dir && ulpi_nxt) begin
                    if (cap_len < 520) cap_pkt[cap_len] = ulpi_rxdata;
                    cap_len++;
                end
            end
            if (cap_len != 3 || cap_pkt[0] != 8'hC3 || cap_pkt[1] != 8'h00 || cap_pkt[2] != 8'h00)
                $fatal(1, "ZLP OUT unexpected wire bytes: len=%0d [0]=0x%02x [1]=0x%02x [2]=0x%02x",
                       cap_len, cap_pkt[0], cap_pkt[1], cap_pkt[2]);
            wait (dut.hl_state == dut.HL_XFER_WAIT_RESP);
            @(negedge clk);
            ulpi_txenable = 1'b1; ulpi_txdata = 8'h42; ulpi_stp = 1'b0;
            do @(posedge clk); while (!ulpi_nxt);
            @(negedge clk);
            ulpi_txenable = 1'b0; ulpi_txdata = 8'h00; ulpi_stp = 1'b1;
            @(posedge clk);
            @(negedge clk);
            ulpi_stp = 1'b0;
            wait_done();

            // 3. 512-byte IN transfer (device sends DATA0 + 512 bytes + independent CRC16).
            write_reg(12'h00c, (32'd1 << 16) | (32'd5 << 8) | 32'h04);
            wait (dut.hl_state == dut.HL_XFER_WAIT_RESP);
            // Send DATA0 PID (0x43)
            @(negedge clk);
            ulpi_txenable = 1'b1; ulpi_txdata = 8'h43; ulpi_stp = 1'b0;
            do @(posedge clk); while (!ulpi_nxt);
            crc = 16'hffff;
            for (int i = 0; i < 512; i++) begin
                automatic logic [7:0] b = 8'(i ^ (i >> 8) ^ 8'hA5);
                crc = usb_crc16_byte(crc, b);
                @(negedge clk);
                ulpi_txdata = b;
                do @(posedge clk); while (!ulpi_nxt);
            end
            crc = ~crc;
            @(negedge clk); ulpi_txdata = crc[7:0];
            do @(posedge clk); while (!ulpi_nxt);
            @(negedge clk); ulpi_txdata = crc[15:8];
            do @(posedge clk); while (!ulpi_nxt);
            // Assert STP
            @(negedge clk);
            ulpi_txenable = 1'b0; ulpi_txdata = 8'h00; ulpi_stp = 1'b1;
            @(posedge clk);
            @(negedge clk);
            ulpi_stp = 1'b0;
            wait_done();
            read_reg(12'h008, status);
            read_reg(12'h018, info);
            if (status[2] || info[10]) $fatal(1, "512-byte IN unexpectedly errored");
            if (status[19:12] != 8'hFF)
                $fatal(1, "512-byte IN HOST_STATUS rx_len expected saturated 0xFF, got 0x%02x", status[19:12]);
            if (info[9:0] != 10'd512)
                $fatal(1, "512-byte IN HOST_XFER_INFO rx_len expected 512, got %0d", info[9:0]);
            for (int w = 0; w < 128; w++) begin
                automatic logic [31:0] exp = {
                    8'((w*4+3) ^ ((w*4+3) >> 8) ^ 8'hA5),
                    8'((w*4+2) ^ ((w*4+2) >> 8) ^ 8'hA5),
                    8'((w*4+1) ^ ((w*4+1) >> 8) ^ 8'hA5),
                    8'((w*4+0) ^ ((w*4+0) >> 8) ^ 8'hA5)
                };
                read_reg(12'h600 + 12'(w * 4), word);
                if (word != exp)
                    $fatal(1, "512-byte IN RX_BUF mismatch at word %0d: got 0x%08x exp 0x%08x", w, word, exp);
                if (w < 16) begin
                    read_reg(12'h080 + 12'(w * 4), word);
                    if (word != exp)
                        $fatal(1, "legacy RX_BUF alias mismatch at word %0d", w);
                end
            end

            // 4. Valid IN ZLP (DATA0 + 0x00 + 0x00 CRC16 -> accepted with rx_len=0, no error).
            write_reg(12'h00c, (32'd1 << 16) | (32'd5 << 8) | 32'h04);
            wait (dut.hl_state == dut.HL_XFER_WAIT_RESP);
            @(negedge clk);
            ulpi_txenable = 1'b1; ulpi_txdata = 8'h43; ulpi_stp = 1'b0;
            do @(posedge clk); while (!ulpi_nxt);
            @(negedge clk); ulpi_txdata = 8'h00;
            do @(posedge clk); while (!ulpi_nxt);
            @(negedge clk); ulpi_txdata = 8'h00;
            do @(posedge clk); while (!ulpi_nxt);
            @(negedge clk);
            ulpi_txenable = 1'b0; ulpi_txdata = 8'h00; ulpi_stp = 1'b1;
            @(posedge clk);
            @(negedge clk);
            ulpi_stp = 1'b0;
            wait_done();
            read_reg(12'h008, status);
            read_reg(12'h018, info);
            if (status[2] || info[10] || info[9:0] != 10'd0)
                $fatal(1, "IN ZLP failed: status=0x%08x info=0x%08x", status, info);

            // 5. Truncated PID-only DATA0 (STP with 0 CRC bytes -> must flag error).
            write_reg(12'h00c, (32'd1 << 16) | (32'd5 << 8) | 32'h04);
            wait (dut.hl_state == dut.HL_XFER_WAIT_RESP);
            @(negedge clk);
            ulpi_txenable = 1'b1; ulpi_txdata = 8'h43; ulpi_stp = 1'b0;
            do @(posedge clk); while (!ulpi_nxt);
            @(negedge clk);
            ulpi_txenable = 1'b0; ulpi_txdata = 8'h00; ulpi_stp = 1'b1;
            @(posedge clk);
            @(negedge clk);
            ulpi_stp = 1'b0;
            wait_done();
            read_reg(12'h008, status);
            read_reg(12'h018, info);
            if (!status[2] || !info[10])
                $fatal(1, "truncated PID-only DATA0 was not rejected");

            // 6. Babble IN transfer (513 payload bytes + CRC16 -> must flag error).
            write_reg(12'h00c, (32'd1 << 16) | (32'd5 << 8) | 32'h04);
            wait (dut.hl_state == dut.HL_XFER_WAIT_RESP);
            @(negedge clk);
            ulpi_txenable = 1'b1; ulpi_txdata = 8'h43; ulpi_stp = 1'b0;
            do @(posedge clk); while (!ulpi_nxt);
            crc = 16'hffff;
            for (int i = 0; i < 513; i++) begin
                automatic logic [7:0] b = 8'(i);
                crc = usb_crc16_byte(crc, b);
                @(negedge clk);
                ulpi_txdata = b;
                do @(posedge clk); while (!ulpi_nxt);
            end
            crc = ~crc;
            @(negedge clk); ulpi_txdata = crc[7:0];
            do @(posedge clk); while (!ulpi_nxt);
            @(negedge clk); ulpi_txdata = crc[15:8];
            do @(posedge clk); while (!ulpi_nxt);
            @(negedge clk);
            ulpi_txenable = 1'b0; ulpi_txdata = 8'h00; ulpi_stp = 1'b1;
            @(posedge clk);
            @(negedge clk);
            ulpi_stp = 1'b0;
            wait_done();
            read_reg(12'h008, status);
            read_reg(12'h018, info);
            if (!status[2] || !info[10])
                $fatal(1, "513-byte babble IN was not rejected with error");

            // 7. 8-byte OP_SETUP via legacy 0x040..0x044 alias (GET_DESCRIPTOR to addr 0, ep 0).
            write_reg(12'h040, 32'h0100_0680);
            write_reg(12'h044, 32'h0012_0000);
            write_reg(12'h00c, (32'd8 << 20) | 32'h02);
            wait (dut.hl_state == dut.HL_XFER_SEND_TOK);
            do @(posedge clk); while (!(ulpi_dir && ulpi_nxt));
            cap_len = 0;
            while (ulpi_dir) begin
                @(posedge clk);
                if (ulpi_dir && ulpi_nxt) begin
                    if (cap_len < 520) cap_pkt[cap_len] = ulpi_rxdata;
                    cap_len++;
                end
            end
            if (cap_len != 3 || cap_pkt[0] != 8'h2D || cap_pkt[1] != 8'h00 || cap_pkt[2] != 8'h10)
                $fatal(1, "OP_SETUP token mismatch: len=%0d [0]=0x%02x [1]=0x%02x [2]=0x%02x",
                       cap_len, cap_pkt[0], cap_pkt[1], cap_pkt[2]);
            wait (dut.hl_state == dut.HL_XFER_SEND_DATA);
            do @(posedge clk); while (!(ulpi_dir && ulpi_nxt));
            cap_len = 0;
            while (ulpi_dir) begin
                @(posedge clk);
                if (ulpi_dir && ulpi_nxt) begin
                    if (cap_len < 520) cap_pkt[cap_len] = ulpi_rxdata;
                    cap_len++;
                end
            end
            if (cap_len != 11 || cap_pkt[0] != 8'hC3 ||
                cap_pkt[1] != 8'h80 || cap_pkt[2] != 8'h06 || cap_pkt[3] != 8'h00 || cap_pkt[4] != 8'h01 ||
                cap_pkt[5] != 8'h00 || cap_pkt[6] != 8'h00 || cap_pkt[7] != 8'h12 || cap_pkt[8] != 8'h00)
                $fatal(1, "OP_SETUP DATA0 mismatch: len=%0d pid=0x%02x payload=%02x %02x %02x %02x %02x %02x %02x %02x",
                       cap_len, cap_pkt[0], cap_pkt[1], cap_pkt[2], cap_pkt[3], cap_pkt[4],
                       cap_pkt[5], cap_pkt[6], cap_pkt[7], cap_pkt[8]);
            crc = 16'hffff;
            for (int i = 0; i < 8; i++) crc = usb_crc16_byte(crc, cap_pkt[1 + i]);
            crc = ~crc;
            if (cap_pkt[9] != crc[7:0] || cap_pkt[10] != crc[15:8])
                $fatal(1, "OP_SETUP DATA0 CRC16 mismatch: got %02x%02x exp %02x%02x",
                       cap_pkt[9], cap_pkt[10], crc[7:0], crc[15:8]);
            wait (dut.hl_state == dut.HL_XFER_WAIT_RESP);
            @(negedge clk);
            ulpi_txenable = 1'b1; ulpi_txdata = 8'h42; ulpi_stp = 1'b0;
            do @(posedge clk); while (!ulpi_nxt);
            @(negedge clk);
            ulpi_txenable = 1'b0; ulpi_txdata = 8'h00; ulpi_stp = 1'b1;
            @(posedge clk);
            @(negedge clk);
            ulpi_stp = 1'b0;
            wait_done();
            read_reg(12'h008, status);
            if (status[2] || status[11:8] != 4'h2)
                $fatal(1, "OP_SETUP did not finish with ACK: status=0x%08x", status);

            $display("PASS: 512-byte TX/RX, ZLP, truncated DATA0, busy write-guard, legacy aliases, OP_SETUP, and babble rejection");
        end
        $finish;
    end
endmodule
