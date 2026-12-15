// de1soc_top.sv - DOOM SoC on the Terasic DE1-SoC (Cyclone V 5CSEMA5F31C6).
//
// Port names follow Terasic's DE1_SOC_golden_top (System Builder), so the
// pin assignments in doom_de1soc.qsf are copied unchanged.
//
//   CLOCK_50   50 MHz system clock (CPU, SDRAM, loader, PS/2, UART)
//   pix_clk    25 MHz = CLOCK_50 / 2 (register divider), VGA 640x480@60
//   DRAM_CLK   CLOCK_50 inverted (DDIO output), SDRAM samples mid-cycle
//   KEY[0]     reset (CPU then waits for a load, or KEY[1])
//   KEY[1]     run: start the CPU from what is already in SDRAM
//   SW[0]      HEX always shows frame counter / scancode
//   GPIO_0[0]  UART TX, 115200 8N1, 3.3 V (header pin 1; GND = pin 12)
//
// LEDR: 0 SDRAM init done, 1 loader owns memory (CPU held), 2 CPU running,
//       3 program exited, 4 exit code != 0, 5 CPU trap, 6 bus fault,
//       7 JTAG loader activity, 8 PS/2 key activity, 9 heartbeat (1 Hz)
// HEX5..HEX0 (first match):
//       bus fault          -> fault address [23:0]
//       exited             -> exit code [23:0]
//       CPU held (loading) -> words written by the loader [23:0]
//       running (or SW[0]) -> HEX5-4 last PS/2 scancode, HEX3-0 frame count
module de1soc_top (
    input  logic        CLOCK_50,

    input  logic [3:0]  KEY,
    input  logic [9:0]  SW,
    output logic [9:0]  LEDR,
    output logic [6:0]  HEX0,
    output logic [6:0]  HEX1,
    output logic [6:0]  HEX2,
    output logic [6:0]  HEX3,
    output logic [6:0]  HEX4,
    output logic [6:0]  HEX5,

    output logic [7:0]  VGA_R,
    output logic [7:0]  VGA_G,
    output logic [7:0]  VGA_B,
    output logic        VGA_CLK,
    output logic        VGA_BLANK_N,
    output logic        VGA_SYNC_N,
    output logic        VGA_HS,
    output logic        VGA_VS,

    inout  wire         PS2_CLK,
    inout  wire         PS2_DAT,

    output logic [12:0] DRAM_ADDR,
    output logic [1:0]  DRAM_BA,
    output logic        DRAM_CAS_N,
    output logic        DRAM_CKE,
    output logic        DRAM_CLK,
    output logic        DRAM_CS_N,
    inout  wire  [15:0] DRAM_DQ,
    output logic        DRAM_LDQM,
    output logic        DRAM_RAS_N,
    output logic        DRAM_UDQM,
    output logic        DRAM_WE_N,

    inout  wire  [35:0] GPIO_0
);
    localparam int CLK_HZ = 50_000_000;

    /* verilator lint_off UNUSEDSIGNAL */
    logic [9:0] sw_unused;
    logic [1:0] key_unused;
    /* verilator lint_on UNUSEDSIGNAL */
    assign sw_unused  = SW;
    assign key_unused = KEY[3:2];

    // ------------------------------------------------------------------
    // Clocks and resets
    // ------------------------------------------------------------------
    wire clk = CLOCK_50;

    logic pix_clk = 1'b0;
    always_ff @(posedge clk)
        pix_clk <= ~pix_clk;

    // Power-on reset: hold reset for 2^16 cycles after configuration.
    logic [15:0] por_cnt = '0;
    logic        por_done = 1'b0;
    always_ff @(posedge clk) begin
        if (!por_done) begin
            por_cnt  <= por_cnt + 16'd1;
            por_done <= &por_cnt;
        end
    end

    logic [2:0] key0_sync = '0;
    logic       rst_n = 1'b0;
    logic       sdram_rst_n = 1'b0;     // same timing; separate net because
                                        // sdram_ctrl may use it asynchronously
    always_ff @(posedge clk) begin
        key0_sync   <= {key0_sync[1:0], KEY[0]};
        rst_n       <= por_done && key0_sync[2];
        sdram_rst_n <= por_done && key0_sync[2];
    end

    logic [1:0] pix_rst_sync;
    always_ff @(posedge pix_clk)
        pix_rst_sync <= {pix_rst_sync[0], ~rst_n};

    // KEY[1] (active low) -> run pulse.
    logic [2:0] key1_sync = '0;
    logic       run_pulse;
    always_ff @(posedge clk) begin
        key1_sync <= {key1_sync[1:0], ~KEY[1]};
        run_pulse <= key1_sync[1] && !key1_sync[2];
    end

    // ------------------------------------------------------------------
    // SDRAM controller (IS42S16320D, 64 MiB)
    // ------------------------------------------------------------------
    logic        ext_valid, ext_ready, init_done;
    logic [25:2] ext_addr;
    logic [31:0] ext_wdata, ext_rdata;
    logic [3:0]  ext_wstrb;
    logic [1:0]  sdram_dqm;
    logic [15:0] sdram_dq_o;
    logic        sdram_dq_oe;

    sdram_ctrl #(.CLK_HZ(CLK_HZ), .CAS_LATENCY(2)) u_sdram (
        .clk(clk), .rst_n(sdram_rst_n),
        .valid(ext_valid), .addr(ext_addr), .wdata(ext_wdata), .wstrb(ext_wstrb),
        .ready(ext_ready), .rdata(ext_rdata), .init_done(init_done),
        .sdram_a(DRAM_ADDR), .sdram_ba(DRAM_BA), .sdram_cs_n(DRAM_CS_N),
        .sdram_ras_n(DRAM_RAS_N), .sdram_cas_n(DRAM_CAS_N), .sdram_we_n(DRAM_WE_N),
        .sdram_cke(DRAM_CKE), .sdram_dqm(sdram_dqm),
        .sdram_dq_o(sdram_dq_o), .sdram_dq_oe(sdram_dq_oe), .sdram_dq_i(DRAM_DQ)
    );

    assign DRAM_DQ   = sdram_dq_oe ? sdram_dq_o : 16'hzzzz;
    assign DRAM_LDQM = sdram_dqm[0];
    assign DRAM_UDQM = sdram_dqm[1];

`ifdef VERILATOR
    assign DRAM_CLK = ~clk;
`else
    // DRAM_CLK = inverted CLOCK_50 through a DDIO output register: high
    // half of CLOCK_50 drives 0, low half drives 1.
    altddio_out #(
        .extend_oe_disable      ("OFF"),
        .intended_device_family ("Cyclone V"),
        .invert_output          ("OFF"),
        .lpm_hint               ("UNUSED"),
        .lpm_type               ("altddio_out"),
        .oe_reg                 ("UNREGISTERED"),
        .power_up_high          ("OFF"),
        .width                  (1)
    ) u_dram_clk (
        .datain_h   (1'b0),
        .datain_l   (1'b1),
        .outclock   (clk),
        .dataout    (DRAM_CLK),
        .aclr       (1'b0),
        .aset       (1'b0),
        .oe         (1'b1),
        .outclocken (1'b1),
        .sclr       (1'b0),
        .sset       (1'b0),
        .oe_out     ()
    );
`endif

    // ------------------------------------------------------------------
    // JTAG loader
    // ------------------------------------------------------------------
    logic        ld_valid, ld_ready, ld_grant, cpu_hold;
    logic [25:2] ld_addr;
    logic [31:0] ld_wdata, ld_rdata;
    logic [3:0]  ld_wstrb;
    logic        ld_activity;
    logic [23:0] ld_words;

    logic        trap, done, bus_fault, cpu_running, frame_valid;
    logic [31:0] exit_code;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0] fault_addr;        // HEX shows [23:0]
    /* verilator lint_on UNUSEDSIGNAL */

    jtag_loader u_loader (
        .clk(clk), .rst_n(rst_n),
        .ld_valid(ld_valid), .ld_addr(ld_addr), .ld_wdata(ld_wdata),
        .ld_wstrb(ld_wstrb), .ld_ready(ld_ready), .ld_rdata(ld_rdata),
        .cpu_hold(cpu_hold), .grant(ld_grant), .run_pulse(run_pulse),
        .init_done(init_done), .cpu_running(cpu_running), .done(done),
        .bus_fault(bus_fault), .trap(trap),
        .activity(ld_activity), .word_count(ld_words)
    );

    // ------------------------------------------------------------------
    // Keyboard and console
    // ------------------------------------------------------------------
    logic       key_push;
    logic [8:0] key_event;
    logic [7:0] ps2_code;
    /* verilator lint_off UNUSEDSIGNAL */
    logic       ps2_frame_error, uart_overflow, uart_busy;
    /* verilator lint_on UNUSEDSIGNAL */

    assign PS2_CLK = 1'bz;      // receive only; on-board pull-ups
    assign PS2_DAT = 1'bz;

    ps2_keyboard #(.CLK_HZ(CLK_HZ)) u_ps2 (
        .clk(clk), .rst(!rst_n), .ps2_clk(PS2_CLK), .ps2_data(PS2_DAT),
        .key_push(key_push), .key_event(key_event),
        .last_code(ps2_code), .frame_error(ps2_frame_error)
    );

    logic       console_valid, uart_full, uart_tx_pin;
    logic [7:0] console_data;

    uart_tx #(.CLK_HZ(CLK_HZ), .BAUD(115_200)) u_uart (
        .clk(clk), .rst(!rst_n), .in_valid(console_valid), .in_data(console_data),
        .full(uart_full), .overflow(uart_overflow), .busy(uart_busy), .tx(uart_tx_pin)
    );

    assign GPIO_0[0]    = uart_tx_pin;
    assign GPIO_0[35:1] = {35{1'bz}};

    // ------------------------------------------------------------------
    // CPU core
    // ------------------------------------------------------------------
    logic        fb_we;
    logic [15:0] fb_waddr;
    logic [31:0] fb_wdata;

    doom_core u_core (
        .clk(clk), .rst_n(rst_n),
        .cpu_hold(cpu_hold), .ld_grant(ld_grant), .cpu_running(cpu_running),
        .trap(trap), .done(done), .exit_code(exit_code),
        .bus_fault(bus_fault), .fault_addr(fault_addr), .frame_valid(frame_valid),
        .console_valid(console_valid), .console_data(console_data),
        .console_ready(!uart_full),
        .key_push(key_push), .key_event(key_event),
        .disk_size(32'd0),
        .fb_we(fb_we), .fb_addr(fb_waddr), .fb_wdata(fb_wdata),
        .ext_valid(ext_valid), .ext_addr(ext_addr), .ext_wdata(ext_wdata),
        .ext_wstrb(ext_wstrb), .ext_ready(ext_ready), .ext_rdata(ext_rdata),
        .ld_valid(ld_valid), .ld_addr(ld_addr), .ld_wdata(ld_wdata),
        .ld_wstrb(ld_wstrb), .ld_ready(ld_ready), .ld_rdata(ld_rdata)
    );

    // ------------------------------------------------------------------
    // Framebuffer (64000 x RGB888 in M10K) and VGA
    // ------------------------------------------------------------------
    logic [23:0] fb_pix, fb_rdata;
    logic [15:0] fb_raddr;

    xrgb_pack #(.PIX_W(24)) u_pack (.xrgb(fb_wdata), .pix(fb_pix));

    fb_dualport #(.PIX_W(24)) u_fb (
        .wr_clk(clk), .wr_en(fb_we), .wr_addr(fb_waddr), .wr_data(fb_pix),
        .rd_clk(pix_clk), .rd_addr(fb_raddr), .rd_data(fb_rdata)
    );

    logic       vga_de;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [9:0] pix_x, pix_y;
    logic       vblank, frame_start;
    /* verilator lint_on UNUSEDSIGNAL */

    vga_scanout #(.PIX_W(24), .BPC(8)) u_vga (
        .pix_clk(pix_clk), .rst(pix_rst_sync[1]),
        .fb_addr(fb_raddr), .fb_data(fb_rdata),
        .vga_r(VGA_R), .vga_g(VGA_G), .vga_b(VGA_B),
        .vga_hs(VGA_HS), .vga_vs(VGA_VS), .de(vga_de),
        .pix_x(pix_x), .pix_y(pix_y), .vblank(vblank), .frame_start(frame_start)
    );

    // ADV7123 latches RGB/BLANK on the rising edge of VGA_CLK; data changes
    // on the rising edge of pix_clk, so clock the DAC in the middle.
    assign VGA_CLK     = ~pix_clk;
    assign VGA_BLANK_N = vga_de;
    assign VGA_SYNC_N  = 1'b0;

    // ------------------------------------------------------------------
    // LEDs and 7-segment displays
    // ------------------------------------------------------------------
    localparam int STRETCH = CLK_HZ / 20;          // 50 ms
    localparam int SCW     = $clog2(STRETCH);
    localparam logic [SCW-1:0] STRETCH_INIT = SCW'(STRETCH - 1);
    localparam logic [25:0]    HB_HALF      = 26'(CLK_HZ / 2 - 1);

    logic [25:0] hb_cnt = '0;
    logic        heartbeat = 1'b0;
    logic [SCW-1:0] jtag_led_cnt = '0, key_led_cnt = '0;
    logic        ld_activity_d = 1'b0;
    logic [15:0] frame_count;

    always_ff @(posedge clk) begin
        if (hb_cnt == HB_HALF) begin
            hb_cnt    <= '0;
            heartbeat <= ~heartbeat;
        end else begin
            hb_cnt <= hb_cnt + 26'd1;
        end

        ld_activity_d <= ld_activity;
        if (ld_activity != ld_activity_d)
            jtag_led_cnt <= STRETCH_INIT;
        else if (jtag_led_cnt != '0)
            jtag_led_cnt <= jtag_led_cnt - 1'b1;

        if (key_push)
            key_led_cnt <= STRETCH_INIT;
        else if (key_led_cnt != '0)
            key_led_cnt <= key_led_cnt - 1'b1;

        if (!rst_n)
            frame_count <= '0;
        else if (frame_valid)
            frame_count <= frame_count + 16'd1;
    end

    assign LEDR = {heartbeat, key_led_cnt != '0, jtag_led_cnt != '0,
                   bus_fault, trap, done && exit_code != 32'd0, done,
                   cpu_running, ld_grant, init_done};

    logic [23:0] hex_value;
    always_comb begin
        if (SW[0])
            hex_value = {ps2_code, frame_count};
        else if (bus_fault)
            hex_value = fault_addr[23:0];
        else if (done)
            hex_value = exit_code[23:0];
        else if (cpu_hold)
            hex_value = ld_words;
        else
            hex_value = {ps2_code, frame_count};
    end

    hex7seg u_h0 (.value(hex_value[3:0]),   .seg(HEX0));
    hex7seg u_h1 (.value(hex_value[7:4]),   .seg(HEX1));
    hex7seg u_h2 (.value(hex_value[11:8]),  .seg(HEX2));
    hex7seg u_h3 (.value(hex_value[15:12]), .seg(HEX3));
    hex7seg u_h4 (.value(hex_value[19:16]), .seg(HEX4));
    hex7seg u_h5 (.value(hex_value[23:20]), .seg(HEX5));

endmodule

// Hex digit to DE1-SoC 7-segment pattern (active low, seg[0] = a ... seg[6] = g).
/* verilator lint_off DECLFILENAME */
module hex7seg (
    input  logic [3:0] value,
    output logic [6:0] seg
);
    always_comb begin
        unique case (value)
            4'h0: seg = 7'b1000000;
            4'h1: seg = 7'b1111001;
            4'h2: seg = 7'b0100100;
            4'h3: seg = 7'b0110000;
            4'h4: seg = 7'b0011001;
            4'h5: seg = 7'b0010010;
            4'h6: seg = 7'b0000010;
            4'h7: seg = 7'b1111000;
            4'h8: seg = 7'b0000000;
            4'h9: seg = 7'b0010000;
            4'hA: seg = 7'b0001000;
            4'hB: seg = 7'b0000011;
            4'hC: seg = 7'b1000110;
            4'hD: seg = 7'b0100001;
            4'hE: seg = 7'b0000110;
            default: seg = 7'b0001110;  // F
        endcase
    end
endmodule
