// Licensed under the Apache-2.0 license

// Testbench AXI4 subordinate: a byte memory plus one FIFO register.
//
// Memory: the low MEM_AW address bits index a byte array, initialised to a pattern of TAG and the
// address. The register at offset FIFO_OFF pops on every read beat and pushes on every write beat:
// a read returns {TAG, pop count} and a write is appended to wr_log.
// Signals are sampled at the rising clock edge and driven one time unit after it.
module axi_tb_sub #(
    parameter int AW = 32,
    parameter int DW = 32,
    parameter int IW = 8,
    parameter int UW = 32,
    parameter int MEM_AW = 12,
    parameter logic [7:0] TAG = 8'h00,
    parameter logic [MEM_AW-1:0] FIFO_OFF = 'hF00,
    parameter bit LITE = 1'b0,         // Count bursts as errors.
    parameter bit NO_FIXED = 1'b0,     // Count FIXED transactions of any length as errors.
    parameter int STALL = 30,
    parameter string NAME = "sub"
) (
    input  logic            clk,
    input  logic            rst_n,
    input  logic [IW-1:0]   awid,
    input  logic [AW-1:0]   awaddr,
    input  logic [7:0]      awlen,
    input  logic [2:0]      awsize,
    input  logic [1:0]      awburst,
    input  logic [UW-1:0]   awuser,
    input  logic            awvalid,
    output logic            awready,
    input  logic [DW-1:0]   wdata,
    input  logic [DW/8-1:0] wstrb,
    input  logic            wlast,
    input  logic            wvalid,
    output logic            wready,
    output logic [IW-1:0]   bid,
    output logic [1:0]      bresp,
    output logic            bvalid,
    input  logic            bready,
    input  logic [IW-1:0]   arid,
    input  logic [AW-1:0]   araddr,
    input  logic [7:0]      arlen,
    input  logic [2:0]      arsize,
    input  logic [1:0]      arburst,
    input  logic [UW-1:0]   aruser,
    input  logic            arvalid,
    output logic            arready,
    output logic [IW-1:0]   rid,
    output logic [DW-1:0]   rdata,
    output logic [1:0]      rresp,
    output logic            rlast,
    output logic            rvalid,
    input  logic            rready
);
    localparam int NB = DW / 8;
    localparam int LB = $clog2(NB);

    logic [7:0] mem [2**MEM_AW];
    logic [31:0] wr_log [$];
    int pop_count = 0;
    int latency = 0;              // Cycles before the first read beat and before the write response.
    int errors = 0;
    int ar_count = 0;
    int aw_count = 0;
    int fixed_rd_bursts = 0;      // FIXED transactions seen, single-beat ones included.
    int fixed_wr_bursts = 0;
    int max_rd_len = 0;
    logic [UW-1:0] last_aruser = '0;
    logic [UW-1:0] last_awuser = '0;
    logic [AW-1:0] last_araddr = '0;
    logic [AW-1:0] last_awaddr = '0;

    function automatic logic [7:0] init_byte(input int a);
        return TAG ^ 8'(a) ^ 8'(a >> 8) ^ 8'h5a;
    endfunction

    initial begin
        for (int i = 0; i < 2**MEM_AW; i++) mem[i] = init_byte(i);
        awready = 0; wready = 0; bvalid = 0; arready = 0; rvalid = 0;
        bid = '0; bresp = '0; rid = '0; rdata = '0; rresp = '0; rlast = 0;
    end

    task automatic stall();
        while ($urandom_range(99) < STALL) @(posedge clk);
    endtask

    // Address of beat i.
    function automatic logic [AW-1:0] beat_addr(input logic [AW-1:0] a, input logic [2:0] size,
                                                input logic [1:0] burst, input int i);
        logic [AW-1:0] aligned;
        if (burst == 2'b00 || i == 0) return a;
        aligned = (a >> size) << size;
        return aligned + (AW'(i) << size);
    endfunction

    // Read channel.
    initial begin
        logic [IW-1:0] id;
        logic [AW-1:0] addr, ba;
        logic [7:0] len;
        logic [2:0] size;
        logic [1:0] burst;
        logic [DW-1:0] d;
        logic [31:0] fifo_word;
        @(posedge rst_n);
        forever begin
            stall();
            #1 arready = 1'b1;
            do @(posedge clk); while (!(arvalid && rst_n));
            id = arid; addr = araddr; len = arlen; size = arsize; burst = arburst;
            last_aruser = aruser; last_araddr = araddr;
            #1 arready = 1'b0;
            ar_count++;
            if (int'(len) > max_rd_len) max_rd_len = int'(len);
            if (burst == 2'b00) begin
                fixed_rd_bursts++;
                if (NO_FIXED) begin $display("ERROR %s: FIXED read burst len=%0d", NAME, len); errors++; end
            end
            if (LITE && len != 0) begin $display("ERROR %s: read burst on a Lite port", NAME); errors++; end
            if ((1 << size) > NB) begin $display("ERROR %s: ARSIZE %0d too wide", NAME, size); errors++; end
            repeat (latency) @(posedge clk);
            for (int i = 0; i <= int'(len); i++) begin
                ba = beat_addr(addr, size, burst, i);
                d = '0;
                if (ba[MEM_AW-1:0] == FIFO_OFF) begin
                    fifo_word = {TAG, 24'(pop_count)};
                    pop_count++;
                    for (int l = 0; l < NB; l++) d[8*l +: 8] = fifo_word[8*(l % 4) +: 8];
                end else begin
                    // Drive every lane of the bus word from memory; the manager picks its lanes.
                    for (int l = 0; l < NB; l++) begin
                        d[8*l +: 8] = mem[{ba[MEM_AW-1:LB], LB'(l)}];
                    end
                end
                stall();
                #1;
                rid = id; rdata = d; rresp = 2'b00; rlast = (i == int'(len)); rvalid = 1'b1;
                do @(posedge clk); while (!rready);
                #1 rvalid = 1'b0;
            end
        end
    end

    // Write channel.
    initial begin
        logic [IW-1:0] id;
        logic [AW-1:0] addr, ba;
        logic [7:0] len;
        logic [2:0] size;
        logic [1:0] burst;
        logic [31:0] fifo_word;
        logic [DW-1:0] w_d;
        logic [DW/8-1:0] w_s;
        int lo, hi;
        @(posedge rst_n);
        forever begin
            stall();
            #1 awready = 1'b1;
            do @(posedge clk); while (!(awvalid && rst_n));
            id = awid; addr = awaddr; len = awlen; size = awsize; burst = awburst;
            last_awuser = awuser; last_awaddr = awaddr;
            #1 awready = 1'b0;
            aw_count++;
            if (burst == 2'b00) begin
                fixed_wr_bursts++;
                if (NO_FIXED) begin $display("ERROR %s: FIXED write burst len=%0d", NAME, len); errors++; end
            end
            if (LITE && len != 0) begin $display("ERROR %s: write burst on a Lite port", NAME); errors++; end
            for (int i = 0; i <= int'(len); i++) begin
                stall();
                #1 wready = 1'b1;
                do @(posedge clk); while (!wvalid);
                w_d = wdata; w_s = wstrb;
                if (wlast !== (i == int'(len))) begin
                    $display("ERROR %s: WLAST %b at beat %0d of %0d (addr=%h)", NAME, wlast, i, len, addr);
                    errors++;
                end
                #1 wready = 1'b0;
                ba = beat_addr(addr, size, burst, i);
                if (ba[MEM_AW-1:0] == FIFO_OFF) begin
                    fifo_word = '0;
                    for (int l = 0; l < NB; l++) if (w_s[l]) fifo_word[8*(l % 4) +: 8] = w_d[8*l +: 8];
                    wr_log.push_back(fifo_word);
                end else begin
                    lo = int'(ba[LB-1:0]);
                    hi = ((lo >> size) << size) + (1 << size);
                    for (int l = 0; l < NB; l++) begin
                        if (w_s[l]) begin
                            if (l < lo || l >= hi) begin
                                $display("ERROR %s: WSTRB lane %0d outside the beat (addr=%h size=%0d)", NAME, l, ba, size);
                                errors++;
                            end
                            mem[{ba[MEM_AW-1:LB], LB'(l)}] = w_d[8*l +: 8];
                        end
                    end
                end
            end
            repeat (latency) @(posedge clk);
            stall();
            #1;
            bid = id; bresp = 2'b00; bvalid = 1'b1;
            do @(posedge clk); while (!bready);
            #1 bvalid = 1'b0;
        end
    end
endmodule
