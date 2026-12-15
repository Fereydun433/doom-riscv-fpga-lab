// jtag_loader.sv - load firmware and data into external memory over JTAG.
//
// Uses Intel's Virtual JTAG (sld_virtual_jtag), so the USB-Blaster II that
// programs the FPGA also loads memory: no SD card or UART needed. The host
// side is scripts/de1soc/load.tcl (quartus_stp).
//
// Virtual IR (4 bits) and data registers. All DRs shift LSB first; values
// are 32 bits unless noted:
//
//   IR 1 ID      capture 0x4A4C4431 ("JLD1")
//   IR 2 ADDR    update: set the byte address (bits [25:2] used)
//   IR 3 WRITE   stream: every 32 bits shifted in become one word written
//                at the address, which then increments by 4. One DR scan
//                may carry many words (the first word in the low bits).
//   IR 4 READ    capture: the word returned by the previous READ
//                update: read the word at the address, address += 4
//   IR 5 CTRL    update: bit 0 = hold the CPU in reset and give the
//                memory bus to the loader; bit 1 = clear counters/errors
//   IR 6 STATUS  capture: {word_count[23:0], flags[7:0]}, flags =
//                {trap, bus_fault, done, cpu_running, err_nohold,
//                 overflow, grant, init_done}
//   other        1-bit bypass
//
// WRITE/READ are executed only while the CPU is held (CTRL bit 0); they are
// dropped and err_nohold is set otherwise. hold is set by rst_n (the CPU
// waits for a load after reset) and cleared by CTRL or by run_pulse (a
// button: start the CPU from what is already in memory).
//
// Clock crossing: each command (ADDR, WRITE word, READ, CTRL) is latched in
// the TCK domain together with a toggle bit. The system clock domain
// synchronises the toggle and copies the (by then stable) command into a
// FIFO. Commands are at least 32 TCK cycles apart, so clk must be faster
// than TCK / 8 (50 MHz vs. <= 24 MHz on a USB-Blaster II). The memory side
// must sustain one word per 32 TCK cycles on average (1.3 us at 24 MHz);
// the FIFO absorbs refresh and other stalls. `overflow` reports a loss.
module jtag_loader #(
    parameter int FIFO_AW = 6               // 64-entry command FIFO
) (
    input  logic        clk,
    input  logic        rst_n,

    // Memory master, sdram_ctrl style (valid held until ready pulse).
    output logic        ld_valid,
    output logic [25:2] ld_addr,
    output logic [31:0] ld_wdata,
    output logic [3:0]  ld_wstrb,
    input  logic        ld_ready,
    input  logic [31:0] ld_rdata,

    output logic        cpu_hold,
    input  logic        grant,
    input  logic        run_pulse,

    // Status for the STATUS register.
    input  logic        init_done,
    input  logic        cpu_running,
    input  logic        done,
    input  logic        bus_fault,
    input  logic        trap,

    output logic        activity,           // toggles on each command
    output logic [23:0] word_count
);
    localparam logic [3:0] IR_ID     = 4'd1;
    localparam logic [3:0] IR_ADDR   = 4'd2;
    localparam logic [3:0] IR_WRITE  = 4'd3;
    localparam logic [3:0] IR_READ   = 4'd4;
    localparam logic [3:0] IR_CTRL   = 4'd5;
    localparam logic [3:0] IR_STATUS = 4'd6;

    localparam logic [1:0] C_ADDR  = 2'd0;
    localparam logic [1:0] C_WRITE = 2'd1;
    localparam logic [1:0] C_READ  = 2'd2;
    localparam logic [1:0] C_CTRL  = 2'd3;

    // ------------------------------------------------------------------
    // Virtual JTAG TAP
    // ------------------------------------------------------------------
    logic       tck, tdi, tdo;
    logic [3:0] ir_in;
    logic       st_cdr, st_sdr, st_udr;

    vjtag_tap u_tap (
        .clk(clk),
        .tck(tck), .tdi(tdi), .tdo(tdo), .ir_in(ir_in),
        .virtual_state_cdr(st_cdr),
        .virtual_state_sdr(st_sdr),
        .virtual_state_udr(st_udr)
    );

    // ------------------------------------------------------------------
    // TCK domain
    // ------------------------------------------------------------------
    logic [31:0] status_word;               // from the clk domain
    logic [31:0] read_word;                 // from the clk domain

    logic [31:0] dr;
    logic [4:0]  bitcnt;
    logic [33:0] t_msg;                     // {cmd, data}
    logic        t_tog;
    logic [31:0] dr_next;

    assign dr_next = {tdi, dr[31:1]};
    assign tdo     = dr[0];

    always_ff @(posedge tck) begin
        if (st_cdr) begin
            bitcnt <= 5'd0;
            unique case (ir_in)
                IR_ID:     dr <= 32'h4A4C_4431;
                IR_READ:   dr <= read_word;
                IR_STATUS: dr <= status_word;
                default:   dr <= 32'h0;
            endcase
        end else if (st_sdr) begin
            if (ir_in == IR_ID || ir_in == IR_ADDR || ir_in == IR_WRITE ||
                ir_in == IR_READ || ir_in == IR_CTRL || ir_in == IR_STATUS)
                dr <= dr_next;
            else
                dr <= {31'b0, tdi};          // bypass
            bitcnt <= bitcnt + 5'd1;
            if (ir_in == IR_WRITE && bitcnt == 5'd31) begin
                t_msg <= {C_WRITE, dr_next};
                t_tog <= ~t_tog;
            end
        end else if (st_udr) begin
            if (ir_in == IR_ADDR) begin
                t_msg <= {C_ADDR, dr};
                t_tog <= ~t_tog;
            end else if (ir_in == IR_READ) begin
                t_msg <= {C_READ, dr};
                t_tog <= ~t_tog;
            end else if (ir_in == IR_CTRL) begin
                t_msg <= {C_CTRL, dr};
                t_tog <= ~t_tog;
            end
        end
    end

    // ------------------------------------------------------------------
    // clk domain: toggle synchroniser + command FIFO
    // ------------------------------------------------------------------
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic [2:0] tog_sync;
    logic       tog_seen;
    logic       new_msg;

    always_ff @(posedge clk) begin
        tog_sync <= {tog_sync[1:0], t_tog};
    end

    assign new_msg = tog_sync[2] != tog_seen;

    logic [33:0]      fifo [0:(1 << FIFO_AW) - 1];
    logic [FIFO_AW:0] wr_ptr, rd_ptr;
    logic             fifo_empty, fifo_full, fifo_pop;
    logic [33:0]      head;

    assign fifo_empty = wr_ptr == rd_ptr;
    assign fifo_full  = wr_ptr[FIFO_AW] != rd_ptr[FIFO_AW] &&
                        wr_ptr[FIFO_AW-1:0] == rd_ptr[FIFO_AW-1:0];
    assign head       = fifo[rd_ptr[FIFO_AW-1:0]];

    always_ff @(posedge clk) begin
        if (new_msg && !fifo_full)
            fifo[wr_ptr[FIFO_AW-1:0]] <= t_msg;
    end

    logic overflow, err_nohold, clear_req;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            tog_seen <= tog_sync[2];
            wr_ptr   <= '0;
            overflow <= 1'b0;
        end else begin
            if (clear_req)
                overflow <= 1'b0;
            if (new_msg) begin
                tog_seen <= tog_sync[2];
                if (fifo_full)
                    overflow <= 1'b1;
                else
                    wr_ptr <= wr_ptr + 1'b1;
            end
        end
    end

    // ------------------------------------------------------------------
    // clk domain: command engine
    // ------------------------------------------------------------------
    typedef enum logic [1:0] { S_IDLE, S_WAIT_GRANT, S_BUS } state_t;
    state_t state;
    logic   busy_write;     // current bus transfer is a write

    assign fifo_pop = state == S_IDLE && !fifo_empty;

    always_ff @(posedge clk) begin
        clear_req <= 1'b0;
        if (!rst_n) begin
            state      <= S_IDLE;
            rd_ptr     <= '0;
            ld_valid   <= 1'b0;
            ld_addr    <= '0;
            ld_wdata   <= '0;
            ld_wstrb   <= 4'b0;
            busy_write <= 1'b0;
            cpu_hold   <= 1'b1;
            err_nohold <= 1'b0;
            word_count <= '0;
            read_word  <= '0;
            activity   <= 1'b0;
        end else begin
            if (clear_req) begin
                err_nohold <= 1'b0;
                word_count <= '0;
            end
            if (run_pulse && state == S_IDLE)
                cpu_hold <= 1'b0;

            unique case (state)
                S_IDLE: if (fifo_pop) begin
                    rd_ptr   <= rd_ptr + 1'b1;
                    activity <= ~activity;
                    unique case (head[33:32])
                        C_ADDR:  ld_addr <= head[25:2];
                        C_CTRL: begin
                            cpu_hold  <= head[0];
                            clear_req <= head[1];
                        end
                        default: begin          // C_WRITE, C_READ
                            if (cpu_hold) begin
                                busy_write <= head[33:32] == C_WRITE;
                                ld_wdata   <= head[31:0];
                                ld_wstrb   <= head[33:32] == C_WRITE ? 4'hF : 4'h0;
                                state      <= S_WAIT_GRANT;
                            end else begin
                                err_nohold <= 1'b1;
                            end
                        end
                    endcase
                end
                S_WAIT_GRANT: if (grant) begin
                    ld_valid <= 1'b1;
                    state    <= S_BUS;
                end
                S_BUS: if (ld_ready) begin
                    ld_valid <= 1'b0;
                    ld_addr  <= ld_addr + 1'b1;
                    if (busy_write)
                        word_count <= word_count + 1'b1;
                    else
                        read_word <= ld_rdata;
                    state <= S_IDLE;
                end
                default: state <= S_IDLE;
            endcase
        end
    end

    assign status_word = {word_count, trap, bus_fault, done, cpu_running,
                          err_nohold, overflow, grant, init_done};

endmodule

// ----------------------------------------------------------------------
// vjtag_tap - the vendor Virtual JTAG primitive, or a simulation model.
//
// Quartus: sld_virtual_jtag (altera_mf / sld library, no IP generation
// needed). Verilator: with +define+VJTAG_DPI the TAP signals come from a
// DPI function implemented by the testbench (sim/board/tb_de1soc.cpp),
// sampled on clk (so TCK runs at most clk / 2); otherwise the TAP is idle.
// ----------------------------------------------------------------------
/* verilator lint_off DECLFILENAME */
module vjtag_tap (
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic       clk,         // simulation model only
    /* verilator lint_on UNUSEDSIGNAL */
    output logic       tck,
    output logic       tdi,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic       tdo,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [3:0] ir_in,
    output logic       virtual_state_cdr,
    output logic       virtual_state_sdr,
    output logic       virtual_state_udr
);
`ifdef VERILATOR
 `ifdef VJTAG_DPI
    // Returns {udr, sdr, cdr, ir_in[3:0], tdi, tck}; tdo is the value seen
    // just before this clk edge.
    import "DPI-C" function int vjtag_sim_step(input bit tdo_in);

    logic [8:0] pins;
    always_ff @(posedge clk) begin
        pins <= 9'(vjtag_sim_step(tdo));
    end
    assign tck               = pins[0];
    assign tdi               = pins[1];
    assign ir_in             = pins[5:2];
    assign virtual_state_cdr = pins[6];
    assign virtual_state_sdr = pins[7];
    assign virtual_state_udr = pins[8];
 `else
    assign tck               = 1'b0;
    assign tdi               = 1'b0;
    assign ir_in             = 4'd0;
    assign virtual_state_cdr = 1'b0;
    assign virtual_state_sdr = 1'b0;
    assign virtual_state_udr = 1'b0;
 `endif
`else
    sld_virtual_jtag #(
        .sld_auto_instance_index ("YES"),
        .sld_instance_index      (0),
        .sld_ir_width            (4),
        .sld_sim_action          (""),
        .sld_sim_n_scan          (0),
        .sld_sim_total_length    (0),
        .lpm_type                ("sld_virtual_jtag")
    ) u_vjtag (
        .tck                (tck),
        .tdi                (tdi),
        .tdo                (tdo),
        .ir_in              (ir_in),
        .ir_out             (4'd0),
        .virtual_state_cdr  (virtual_state_cdr),
        .virtual_state_sdr  (virtual_state_sdr),
        .virtual_state_udr  (virtual_state_udr),
        .virtual_state_e1dr (),
        .virtual_state_pdr  (),
        .virtual_state_e2dr (),
        .virtual_state_cir  (),
        .virtual_state_uir  ()
    );
`endif
endmodule
