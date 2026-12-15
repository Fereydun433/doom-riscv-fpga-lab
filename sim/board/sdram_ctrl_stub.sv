// sdram_ctrl_stub.sv - behavioural stand-in for rtl/board/sdram_ctrl.sv
// (same module name and ports) for Verilator tests of the DE1-SoC top.
//
// 64 MiB word array; each request completes LATENCY cycles after valid is
// seen (plus a REFRESH_STALL-cycle stall every REFRESH_EVERY cycles, to
// imitate auto-refresh), with a one-cycle ready pulse. The SDRAM pins idle.
// init_done rises INIT_CYCLES after reset.
/* verilator lint_off DECLFILENAME */
module sdram_ctrl #(
    parameter int CLK_HZ        = 50_000_000,
    parameter int CAS_LATENCY   = 2,
    parameter int LATENCY       = 6,
    parameter int INIT_CYCLES   = 200,
    parameter int REFRESH_EVERY = 390,
    parameter int REFRESH_STALL = 9
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        valid,
    input  logic [25:2] addr,
    input  logic [31:0] wdata,
    input  logic [3:0]  wstrb,
    output logic        ready,
    output logic [31:0] rdata,
    output logic        init_done,
    output logic [12:0] sdram_a,
    output logic [1:0]  sdram_ba,
    output logic        sdram_cs_n,
    output logic        sdram_ras_n,
    output logic        sdram_cas_n,
    output logic        sdram_we_n,
    output logic        sdram_cke,
    output logic [1:0]  sdram_dqm,
    output logic [15:0] sdram_dq_o,
    output logic        sdram_dq_oe,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [15:0] sdram_dq_i
    /* verilator lint_on UNUSEDSIGNAL */
);
    /* verilator lint_off UNUSEDPARAM */
    localparam int UNUSED = CLK_HZ + CAS_LATENCY;
    /* verilator lint_on UNUSEDPARAM */

    logic [31:0] mem [0:(1 << 24) - 1] /*verilator public_flat_rw*/;

    logic [15:0] init_cnt;
    logic [15:0] ref_cnt;
    logic [7:0]  wait_cnt;
    logic        busy;

    always_ff @(posedge clk) begin
        ready <= 1'b0;
        if (!rst_n) begin
            init_cnt  <= '0;
            init_done <= 1'b0;
            ref_cnt   <= '0;
            busy      <= 1'b0;
            wait_cnt  <= '0;
            rdata     <= '0;
        end else begin
            if (!init_done) begin
                init_cnt <= init_cnt + 16'd1;
                if (32'(init_cnt) == INIT_CYCLES)
                    init_done <= 1'b1;
            end
            ref_cnt <= (32'(ref_cnt) == REFRESH_EVERY - 1) ? '0 : ref_cnt + 16'd1;

            if (!busy) begin
                if (valid && init_done && !ready) begin
                    busy     <= 1'b1;
                    wait_cnt <= 8'(LATENCY) +
                                (32'(ref_cnt) < REFRESH_STALL ? 8'(REFRESH_STALL) : 8'd0);
                end
            end else if (!valid) begin
                $error("sdram_ctrl_stub: valid dropped during a transfer");
                busy <= 1'b0;
            end else if (wait_cnt != 8'd0) begin
                wait_cnt <= wait_cnt - 8'd1;
            end else begin
                busy  <= 1'b0;
                ready <= 1'b1;
                rdata <= mem[addr];
                for (int lane = 0; lane < 4; lane++)
                    if (wstrb[lane])
                        mem[addr][lane*8 +: 8] <= wdata[lane*8 +: 8];
            end
        end
    end

    assign sdram_a     = '0;
    assign sdram_ba    = '0;
    assign sdram_cs_n  = 1'b1;
    assign sdram_ras_n = 1'b1;
    assign sdram_cas_n = 1'b1;
    assign sdram_we_n  = 1'b1;
    assign sdram_cke   = 1'b1;
    assign sdram_dqm   = 2'b11;
    assign sdram_dq_o  = '0;
    assign sdram_dq_oe = 1'b0;
endmodule
/* verilator lint_on DECLFILENAME */
