// sdram_ctrl.sv - single-port SDR SDRAM controller for the DE1-SoC FPGA-side
// SDRAM (64 MB, one 16-bit IS42S16320D/F: 4 banks x 8192 rows x 1024 cols).
//
// CPU side: PicoRV32-style native bus, 32-bit words. Each word is one
// BL=2 sequential burst (low halfword at the even column). Byte writes use
// DQM, so no read-modify-write is needed.
//
// Policy: closed page. Every access is ACT -> READ/WRITE with auto-precharge;
// all banks are idle between accesses, so auto-refresh can be issued at any
// time from IDLE and has priority over a new access (never starved: an access
// takes at most ~6 cycles, the refresh interval is ~370 cycles).
//
// Writes are posted: `ready` pulses in the cycle after ACT is issued (data,
// strobes and address are latched); the controller finishes the burst on its
// own. Reads return data CAS_LATENCY + 3 cycles after the access is accepted.
//
// Clock-phase assumption (must match the top level / PLL):
//   SDRAM CLK = inverted clk (DRAM_CLK = ~clk, or a PLL output at 180 deg).
//   All pin outputs are registered on posedge clk and change ~tCO after it;
//   the SDRAM samples them on its rising edge = falling edge of clk, half a
//   period later (10 ns setup / 10 ns - tCO hold window at 50 MHz).
//   A READ registered at posedge r is sampled by the SDRAM half a cycle
//   later; with CAS latency CL its first data word is valid around posedge
//   r + CL (from SDRAM edge r+CL-1 + tAC until SDRAM edge r+CL + tOH, i.e.
//   roughly 5 ns before to 12 ns after that posedge at 50 MHz). The DQ input
//   register samples word 0 at posedge r+CL and word 1 at posedge r+CL+1.
//
// Timing (ISSI IS42S16320F -7 / IS42S16320D -7): tRCD 15, tRP 15, tRC 60,
// tRAS 37, tWR(tDPL) 14, tMRD 14 (>= 2 clk used), tRRD 14 ns; 8192 refreshes
// per 64 ms (7.8125 us). All converted to cycles from CLK_HZ (rounded up).
module sdram_ctrl #(
    parameter int CLK_HZ = 50_000_000,
    parameter int CAS_LATENCY = 2
) (
    input  logic        clk,
    input  logic        rst_n,
    // CPU-side bus (PicoRV32 native style): hold inputs while valid && !ready.
    input  logic        valid,
    input  logic [25:2] addr,        // 64 MiB word address
    input  logic [31:0] wdata,
    input  logic [3:0]  wstrb,       // 0000 = read
    output logic        ready,       // one-cycle pulse when the access completes
    output logic [31:0] rdata,       // valid with ready on reads
    output logic        init_done,
    // SDRAM pins (tristate DQ split; top does: assign DRAM_DQ = dq_oe ? dq_o : 'z)
    output logic [12:0] sdram_a,
    output logic [1:0]  sdram_ba,
    output logic        sdram_cs_n,
    output logic        sdram_ras_n,
    output logic        sdram_cas_n,
    output logic        sdram_we_n,
    output logic        sdram_cke,
    output logic [1:0]  sdram_dqm,   // {UDQM, LDQM}
    output logic [15:0] sdram_dq_o,
    output logic        sdram_dq_oe,
    input  logic [15:0] sdram_dq_i
);
    // ------------------------------------------------------------------
    // Timing parameters (cycles)
    // ------------------------------------------------------------------
    localparam int CLK_KHZ = CLK_HZ / 1000;

    function automatic int ns2cyc(input int ns);
        int c;
        c = (ns * CLK_KHZ + 999_999) / 1_000_000;
        return (c < 1) ? 1 : c;
    endfunction

    function automatic int imax(input int a, input int b);
        return (a > b) ? a : b;
    endfunction

    localparam int BL     = 2;
    localparam int T_RCD  = ns2cyc(15);
    localparam int T_RP   = ns2cyc(15);
    localparam int T_RC   = ns2cyc(60);
    localparam int T_RAS  = ns2cyc(37);
    localparam int T_WR   = ns2cyc(14);
    localparam int T_DAL  = ns2cyc(14 + 15);          // last data-in -> ACT (auto-precharge)
    localparam int T_MRD  = imax(2, ns2cyc(14));
    localparam int T_RFC  = ns2cyc(60);               // REF -> next command (= tRC)

    // Gap (in cycles) from the READ/WRITE command to the next ACT or REF.
    // Read: auto-precharge starts BL cycles after READ (or once tRAS is met);
    // the bus must also be free before a following WRITE drives DQ.
    localparam int RD_GAP = imax(imax(BL + T_RP, T_RAS - T_RCD + T_RP),
                                 imax(T_RC - T_RCD, CAS_LATENCY + BL - T_RCD));
    // Write: precharge starts tWR after the last data word.
    localparam int WR_GAP = imax(imax(BL - 1 + T_WR + T_RP, BL - 1 + T_DAL),
                                 imax(T_RAS - T_RCD + T_RP, T_RC - T_RCD));

    localparam int INIT_CYC = CLK_HZ / 5000;          // 200 us power-up wait
    localparam int INIT_REF = 8;                      // >= 2 required
    localparam int REFI_CYC = CLK_HZ / 128_000 - 16;  // 7.8125 us minus margin

    localparam int TW  = 4;                           // timer width
    localparam int IW  = $clog2(INIT_CYC + 1);
    localparam int RW  = $clog2(REFI_CYC + 1);

    localparam logic [12:0] MODE = {3'b000, 1'b0 /*burst write*/, 2'b00,
                                    3'(CAS_LATENCY), 1'b0 /*sequential*/,
                                    3'b001 /*BL=2*/};

    // {ras_n, cas_n, we_n}
    localparam logic [2:0] C_NOP = 3'b111;
    localparam logic [2:0] C_ACT = 3'b011;
    localparam logic [2:0] C_RD  = 3'b101;
    localparam logic [2:0] C_WR  = 3'b100;
    localparam logic [2:0] C_PRE = 3'b010;
    localparam logic [2:0] C_REF = 3'b001;
    localparam logic [2:0] C_MRS = 3'b000;

    typedef enum logic [2:0] {
        S_INIT_WAIT, S_INIT_REF, S_IDLE, S_RW, S_WR2, S_RD_WAIT
    } state_t;

    state_t          state;
    logic [TW-1:0]   tmr;          // cycles before the next ACT/REF/RD/WR may issue
    logic [IW-1:0]   init_cnt;
    logic [3:0]      iref_cnt;
    logic [RW-1:0]   refi_cnt;
    logic            ref_pend;
    logic [1:0]      rd_cnt;

    // latched request
    logic            req_wr;
    logic [9:0]      req_col;
    logic [31:0]     req_wdata;
    logic [3:0]      req_wstrb;

    // read data path
    logic [15:0]     dq_in_q;      // DQ input register (place in the I/O cell)
    logic [15:0]     rd_lo;

    assign rdata = {dq_in_q, rd_lo};

    always_ff @(posedge clk) begin
        dq_in_q <= sdram_dq_i;
    end

    // Refresh timer: free-running after init, never reset by accesses.
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            refi_cnt <= RW'(REFI_CYC - 1);
        end else if (init_done) begin
            if (refi_cnt == '0) refi_cnt <= RW'(REFI_CYC - 1);
            else                refi_cnt <= refi_cnt - 1'b1;
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state       <= S_INIT_WAIT;
            tmr         <= '0;
            init_cnt    <= IW'(INIT_CYC);
            iref_cnt    <= '0;
            ref_pend    <= 1'b0;
            rd_cnt      <= '0;
            init_done   <= 1'b0;
            ready       <= 1'b0;
            req_wr      <= 1'b0;
            req_col     <= '0;
            req_wdata   <= '0;
            req_wstrb   <= '0;
            rd_lo       <= '0;
            sdram_a     <= '0;
            sdram_ba    <= '0;
            sdram_dq_o  <= '0;
            sdram_cs_n  <= 1'b1;
            {sdram_ras_n, sdram_cas_n, sdram_we_n} <= C_NOP;
            sdram_cke   <= 1'b1;
            sdram_dqm   <= 2'b11;
            sdram_dq_oe <= 1'b0;
        end else begin
            // defaults: NOP, bus released, no ready
            sdram_cs_n  <= 1'b0;
            {sdram_ras_n, sdram_cas_n, sdram_we_n} <= C_NOP;
            sdram_cke   <= 1'b1;
            sdram_dq_oe <= 1'b0;
            ready       <= 1'b0;
            if (tmr != '0) tmr <= tmr - 1'b1;
            if (init_done && refi_cnt == '0) ref_pend <= 1'b1;

            unique case (state)
                S_INIT_WAIT: begin
                    sdram_cs_n <= 1'b1;               // COMMAND INHIBIT
                    sdram_dqm  <= 2'b11;
                    if (init_cnt != '0) begin
                        init_cnt <= init_cnt - 1'b1;
                    end else begin
                        sdram_cs_n <= 1'b0;
                        {sdram_ras_n, sdram_cas_n, sdram_we_n} <= C_PRE;
                        sdram_a  <= 13'b0_0100_0000_0000;   // A10: all banks
                        tmr      <= TW'(T_RP - 1);
                        iref_cnt <= 4'(INIT_REF);
                        state    <= S_INIT_REF;
                    end
                end

                S_INIT_REF: begin
                    sdram_dqm <= 2'b11;
                    if (tmr == '0) begin
                        if (iref_cnt != '0) begin
                            {sdram_ras_n, sdram_cas_n, sdram_we_n} <= C_REF;
                            iref_cnt <= iref_cnt - 1'b1;
                            tmr      <= TW'(T_RFC - 1);
                        end else begin
                            {sdram_ras_n, sdram_cas_n, sdram_we_n} <= C_MRS;
                            sdram_a   <= MODE;
                            sdram_ba  <= 2'b00;
                            tmr       <= TW'(T_MRD - 1);
                            sdram_dqm <= 2'b00;
                            init_done <= 1'b1;
                            state     <= S_IDLE;
                        end
                    end
                end

                S_IDLE: begin
                    sdram_dqm <= 2'b00;
                    if (tmr == '0) begin
                        if (ref_pend) begin
                            {sdram_ras_n, sdram_cas_n, sdram_we_n} <= C_REF;
                            ref_pend <= 1'b0;
                            tmr      <= TW'(T_RFC - 1);
                        end else if (valid && !ready) begin
                            {sdram_ras_n, sdram_cas_n, sdram_we_n} <= C_ACT;
                            sdram_ba  <= addr[12:11];
                            sdram_a   <= addr[25:13];
                            req_wr    <= wstrb != 4'b0000;
                            req_col   <= {addr[10:2], 1'b0};
                            req_wdata <= wdata;
                            req_wstrb <= wstrb;
                            ready     <= wstrb != 4'b0000;   // posted write
                            tmr       <= TW'(T_RCD - 1);
                            state     <= S_RW;
                        end
                    end
                end

                S_RW: begin
                    if (tmr == '0) begin
                        sdram_a <= {2'b00, 1'b1 /*auto-precharge*/, req_col};
                        if (req_wr) begin
                            {sdram_ras_n, sdram_cas_n, sdram_we_n} <= C_WR;
                            sdram_dq_o  <= req_wdata[15:0];
                            sdram_dqm   <= ~req_wstrb[1:0];
                            sdram_dq_oe <= 1'b1;
                            tmr         <= TW'(WR_GAP - 1);
                            state       <= S_WR2;
                        end else begin
                            {sdram_ras_n, sdram_cas_n, sdram_we_n} <= C_RD;
                            sdram_dqm   <= 2'b00;
                            rd_cnt      <= 2'(CAS_LATENCY);
                            tmr         <= TW'(RD_GAP - 1);
                            state       <= S_RD_WAIT;
                        end
                    end
                end

                S_WR2: begin
                    sdram_dq_o  <= req_wdata[31:16];
                    sdram_dqm   <= ~req_wstrb[3:2];
                    sdram_dq_oe <= 1'b1;
                    state       <= S_IDLE;
                end

                S_RD_WAIT: begin
                    // READ at posedge r: word 0 enters dq_in_q at r+CL,
                    // word 1 at r+CL+1. Here at r+CL+1 we keep word 0 and
                    // present {word1, word0} with ready in the next cycle.
                    if (rd_cnt == '0) begin
                        rd_lo <= dq_in_q;
                        ready <= 1'b1;
                        state <= S_IDLE;
                    end else begin
                        rd_cnt <= rd_cnt - 1'b1;
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

    // Compile-time sanity checks.
    initial begin
        if (CAS_LATENCY != 2 && CAS_LATENCY != 3)
            $error("sdram_ctrl: CAS_LATENCY must be 2 or 3");
        if (RD_GAP >= (1 << TW) || WR_GAP >= (1 << TW) || T_RFC >= (1 << TW))
            $error("sdram_ctrl: timer too narrow for CLK_HZ");
    end
endmodule
