// Licensed under the Apache-2.0 license

// Testbench AXI4 manager. One read and one write can run at the same time.
// Signals are sampled at the rising clock edge and driven one time unit after it.
module axi_tb_mgr #(
    parameter int AW = 32,
    parameter int DW = 32,
    parameter int IW = 4,
    parameter int UW = 32,
    parameter int STALL = 30,          // Percent chance of a one-cycle stall on valid or ready.
    parameter string NAME = "mgr"
) (
    input  logic            clk,
    input  logic            rst_n,
    output logic [IW-1:0]   awid,
    output logic [AW-1:0]   awaddr,
    output logic [7:0]      awlen,
    output logic [2:0]      awsize,
    output logic [1:0]      awburst,
    output logic            awlock,
    output logic [UW-1:0]   awuser,
    output logic            awvalid,
    input  logic            awready,
    output logic [DW-1:0]   wdata,
    output logic [DW/8-1:0] wstrb,
    output logic            wlast,
    output logic            wvalid,
    input  logic            wready,
    input  logic [IW-1:0]   bid,
    input  logic [1:0]      bresp,
    input  logic            bvalid,
    output logic            bready,
    output logic [IW-1:0]   arid,
    output logic [AW-1:0]   araddr,
    output logic [7:0]      arlen,
    output logic [2:0]      arsize,
    output logic [1:0]      arburst,
    output logic            arlock,
    output logic [UW-1:0]   aruser,
    output logic            arvalid,
    input  logic            arready,
    input  logic [IW-1:0]   rid,
    input  logic [DW-1:0]   rdata,
    input  logic [1:0]      rresp,
    input  logic            rlast,
    input  logic            rvalid,
    output logic            rready
);
    localparam int TIMEOUT = 20000;

    logic [DW-1:0]   wbuf [256];
    logic [DW/8-1:0] sbuf [256];
    logic [DW-1:0]   rbuf [256];
    logic [1:0]      rrsp [256];
    logic [1:0]      wr_resp;
    logic [1:0]      rd_resp;      // First read response that is not OKAY.
    int              errors = 0;
    int              rd_count = 0;
    int              wr_count = 0;

    initial begin
        awvalid = 0; wvalid = 0; bready = 0; arvalid = 0; rready = 0;
        awid = '0; awaddr = '0; awlen = '0; awsize = '0; awburst = '0; awlock = 0; awuser = '0;
        wdata = '0; wstrb = '0; wlast = 0;
        arid = '0; araddr = '0; arlen = '0; arsize = '0; arburst = '0; arlock = 0; aruser = '0;
    end

    task automatic stall();
        while ($urandom_range(99) < STALL) @(posedge clk);
    endtask

    task automatic rd(input logic [AW-1:0] addr, input int len, input int size,
                      input logic [1:0] burst, input logic [IW-1:0] id, input logic [UW-1:0] user);
        int t;
        stall();
        #1;
        arid = id; araddr = addr; arlen = 8'(len); arsize = 3'(size); arburst = burst;
        aruser = user; arvalid = 1'b1;
        t = 0;
        do begin
            @(posedge clk);
            t++;
            if (t > TIMEOUT) begin
                $display("ERROR %s: AR timeout addr=%h", NAME, addr); errors++; arvalid = 1'b0; return;
            end
        end while (!arready);
        #1 arvalid = 1'b0;
        rd_resp = 2'b00;
        for (int i = 0; i <= len; i++) begin
            stall();
            #1 rready = 1'b1;
            t = 0;
            do begin
                @(posedge clk);
                t++;
                if (t > TIMEOUT) begin
                    $display("ERROR %s: R timeout addr=%h beat=%0d", NAME, addr, i); errors++; rready = 1'b0; return;
                end
            end while (!rvalid);
            rbuf[i] = rdata;
            rrsp[i] = rresp;
            if (rresp != 2'b00 && rd_resp == 2'b00) rd_resp = rresp;
            if (rid !== id) begin
                $display("ERROR %s: RID %h, expected %h (addr=%h)", NAME, rid, id, addr); errors++;
            end
            if (rlast !== (i == len)) begin
                $display("ERROR %s: RLAST %b at beat %0d of %0d (addr=%h)", NAME, rlast, i, len, addr); errors++;
            end
            #1 rready = 1'b0;
        end
        rd_count++;
    endtask

    task automatic wr(input logic [AW-1:0] addr, input int len, input int size,
                      input logic [1:0] burst, input logic [IW-1:0] id, input logic [UW-1:0] user);
        int t;
        stall();
        #1;
        awid = id; awaddr = addr; awlen = 8'(len); awsize = 3'(size); awburst = burst;
        awuser = user; awvalid = 1'b1;
        t = 0;
        do begin
            @(posedge clk);
            t++;
            if (t > TIMEOUT) begin
                $display("ERROR %s: AW timeout addr=%h", NAME, addr); errors++; awvalid = 1'b0; return;
            end
        end while (!awready);
        #1 awvalid = 1'b0;
        for (int i = 0; i <= len; i++) begin
            stall();
            #1;
            wdata = wbuf[i]; wstrb = sbuf[i]; wlast = (i == len); wvalid = 1'b1;
            t = 0;
            do begin
                @(posedge clk);
                t++;
                if (t > TIMEOUT) begin
                    $display("ERROR %s: W timeout addr=%h beat=%0d", NAME, addr, i); errors++; wvalid = 1'b0; return;
                end
            end while (!wready);
            #1 wvalid = 1'b0;
        end
        stall();
        #1 bready = 1'b1;
        t = 0;
        do begin
            @(posedge clk);
            t++;
            if (t > TIMEOUT) begin
                $display("ERROR %s: B timeout addr=%h", NAME, addr); errors++; bready = 1'b0; return;
            end
        end while (!bvalid);
        wr_resp = bresp;
        if (bid !== id) begin
            $display("ERROR %s: BID %h, expected %h (addr=%h)", NAME, bid, id, addr); errors++;
        end
        #1 bready = 1'b0;
        wr_count++;
    endtask
endmodule
