// doom_core.sv - synthesizable DOOM SoC core for FPGA boards.
//
// Same CPU and memory map as rtl/doom_soc.sv (the Verilator model), but
// without internal RAM arrays: main memory is an external memory port in
// the style of rtl/board/sdram_ctrl.sv and the framebuffer is a write-only
// port to a (dual-clock) video RAM outside the core.
//
//   0x0000_0000 .. 0x03FF_FFFF  external memory (64 MiB SDRAM), code + data
//   0x1000_0000  console   W   byte in [7:0]; stalls while console_ready = 0
//   0x1000_0004  exit      W   exit code, stops the CPU (done = 1)
//   0x1000_0008  timer lo  R   cycle counter [31:0], latches [63:32]
//   0x1000_000C  timer hi  R   latched cycle counter [63:32]
//   0x1000_0010  key       R   {valid, 22'b0, pressed, key[7:0]}, pops FIFO
//   0x1000_0014  frame     W   frame presented (frame_valid pulse)
//   0x1000_0020  disk size R   disk_size input (0 on boards without a disk)
//   0x1000_0024 .. 0x1000_0030 disk offset/addr/len/cmd: writes ignored,
//                              cmd reads 0 (never busy)
//   0x2000_0000 .. 0x2003_FFFF framebuffer window, 32-bit 0x00RRGGBB words;
//                              full-word writes go to fb_we/fb_addr/fb_wdata,
//                              reads return 0 (the video RAM is write-only)
//
// Any other access (or an instruction fetch outside external memory) sets
// bus_fault and stops the CPU, like doom_soc.
//
// Cache: CPU accesses to external memory (and only those: MMIO and the
// framebuffer window never reach it) go through rtl/cache.sv, a
// direct-mapped write-through cache in block RAM. CACHE_LINES lines of
// CACHE_LINE_WORDS words; the default 256 x 8 words = 8 KiB (data in 2048 x
// 32 bit = 8 M10K blocks, tags in one more). CACHE_LINES = 0 removes it and
// the CPU talks to the external port directly. Read hits answer in one
// wait state, like on-chip RAM; misses fill a whole line. Stores are
// written through, so external memory is always up to date.
//
// Loader port: while cpu_hold is high the CPU is held in reset and the
// loader owns the external memory port (ld_grant = 1). The handover waits
// for an outstanding CPU memory access (including a cache line fill or
// write-through) to finish, so neither side ever drops `valid` in the
// middle of a transfer. The loader must not drop cpu_hold while it has a
// request outstanding. While the CPU is not running (reset, loader owns
// the bus) the cache is invalidated every cycle, so data written by the
// loader is never shadowed by stale lines.
module doom_core #(
    parameter logic [31:0] STACK_ADDR = 32'h0200_0000,
    parameter int CACHE_LINES = 256,        // 0 = no cache
    parameter int CACHE_LINE_WORDS = 8
) (
    input  logic        clk,
    input  logic        rst_n,          // synchronous, active low

    // CPU run control / loader bus ownership.
    input  logic        cpu_hold,
    output logic        ld_grant,
    output logic        cpu_running,    // CPU out of reset

    // Status.
    output wire         trap,
    output logic        done,
    output logic [31:0] exit_code,
    output logic        bus_fault,
    output logic [31:0] fault_addr,
    output logic        frame_valid,    // 1-cycle pulse per presented frame

    // Console byte stream (e.g. uart_tx). console_ready = !uart_tx.full.
    output logic        console_valid,
    output logic [7:0]  console_data,
    input  logic        console_ready,

    // Keyboard events {pressed, key[7:0]} (ps2_keyboard).
    input  logic        key_push,
    input  logic [8:0]  key_event,

    input  logic [31:0] disk_size,

    // Framebuffer write port (system clock domain).
    output logic        fb_we,
    output logic [15:0] fb_addr,        // word index, 0 .. 63999 used
    output logic [31:0] fb_wdata,       // 0x00RRGGBB

    // External memory master (sdram_ctrl style: hold valid until a
    // one-cycle ready pulse).
    output logic        ext_valid,
    output logic [25:2] ext_addr,
    output logic [31:0] ext_wdata,
    output logic [3:0]  ext_wstrb,
    input  logic        ext_ready,
    input  logic [31:0] ext_rdata,

    // Loader bus (used only while ld_grant = 1).
    input  logic        ld_valid,
    input  logic [25:2] ld_addr,
    input  logic [31:0] ld_wdata,
    input  logic [3:0]  ld_wstrb,
    output logic        ld_ready,
    output logic [31:0] ld_rdata
);
    localparam logic [31:0] EXT_BYTES = 32'h0400_0000;   // 64 MiB

    localparam logic [31:0] CONSOLE_ADDR     = 32'h1000_0000;
    localparam logic [31:0] EXIT_ADDR        = 32'h1000_0004;
    localparam logic [31:0] TIMER_LO_ADDR    = 32'h1000_0008;
    localparam logic [31:0] TIMER_HI_ADDR    = 32'h1000_000C;
    localparam logic [31:0] KEY_ADDR         = 32'h1000_0010;
    localparam logic [31:0] FRAME_ADDR       = 32'h1000_0014;
    localparam logic [31:0] DISK_SIZE_ADDR   = 32'h1000_0020;
    localparam logic [31:0] DISK_OFFSET_ADDR = 32'h1000_0024;
    localparam logic [31:0] DISK_CMD_ADDR    = 32'h1000_0030;

    localparam logic [31:0] FB_BASE = 32'h2000_0000;
    localparam logic [31:0] FB_END  = 32'h2004_0000;

    // ------------------------------------------------------------------
    // Run control. cpu_run drops only when no CPU external access is in
    // flight; the loader gets the bus in the same cycle.
    // ------------------------------------------------------------------
    logic cpu_run;
    logic ext_busy;         // CPU external access (cache transaction) in flight
    logic cpu_resetn;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            cpu_run  <= 1'b0;
            ld_grant <= 1'b0;
        end else if (cpu_hold) begin
            if (!ext_busy) begin
                cpu_run  <= 1'b0;
                ld_grant <= 1'b1;
            end
        end else begin
            cpu_run  <= 1'b1;
            ld_grant <= 1'b0;
        end
    end

    assign cpu_resetn  = rst_n && cpu_run;
    assign cpu_running = cpu_run;

    // ------------------------------------------------------------------
    // 64-bit cycle timer
    // ------------------------------------------------------------------
    logic [63:0] timer_cycles;
    logic [31:0] timer_hi_latch;

    always_ff @(posedge clk) begin
        if (!cpu_resetn)
            timer_cycles <= 64'd0;
        else
            timer_cycles <= timer_cycles + 64'd1;
    end

    // ------------------------------------------------------------------
    // Keyboard FIFO, 16 entries (kept while the CPU is held, cleared on
    // rst_n only, so keys pressed during loading are not lost).
    // ------------------------------------------------------------------
    logic [8:0] key_fifo [0:15];
    logic [3:0] key_wr_ptr;
    logic [3:0] key_rd_ptr;
    logic [4:0] key_count;
    logic       key_pop;
    logic       key_do_push;
    logic       key_do_pop;

    assign key_do_push = key_push && key_count != 5'd16;
    assign key_do_pop  = key_pop && key_count != 5'd0;

    always_ff @(posedge clk) begin
        if (key_do_push)
            key_fifo[key_wr_ptr] <= key_event;
    end

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            key_wr_ptr <= 4'd0;
            key_rd_ptr <= 4'd0;
            key_count  <= 5'd0;
        end else begin
            if (key_do_push)
                key_wr_ptr <= key_wr_ptr + 4'd1;
            if (key_do_pop)
                key_rd_ptr <= key_rd_ptr + 4'd1;
            if (key_do_push && !key_do_pop)
                key_count <= key_count + 5'd1;
            else if (key_do_pop && !key_do_push)
                key_count <= key_count - 5'd1;
        end
    end

    // ------------------------------------------------------------------
    // CPU
    // ------------------------------------------------------------------
    wire        mem_valid;
    wire        mem_instr;
    wire        mem_ready;
    wire [31:0] mem_addr;
    wire [31:0] mem_wdata;
    wire [3:0]  mem_wstrb;
    wire [31:0] mem_rdata;

    // MMIO answers (registered, one wait state) and the cache side.
    logic        io_ready;
    logic [31:0] io_rdata;
    logic        c_ready;
    logic [31:0] c_rdata;

    assign mem_ready = io_ready || c_ready;
    assign mem_rdata = io_ready ? io_rdata : c_rdata;

    picorv32 #(
        .PROGADDR_RESET(32'h0000_0000),
        .STACKADDR(STACK_ADDR),
        .ENABLE_COUNTERS(0),
        .COMPRESSED_ISA(0),
        .BARREL_SHIFTER(1),
        .ENABLE_MUL(0),
        .ENABLE_FAST_MUL(1),
        .ENABLE_DIV(1),
        .ENABLE_IRQ(0),
        .CATCH_MISALIGN(1),
        .CATCH_ILLINSN(1)
    ) cpu (
        .clk(clk),
        .resetn(cpu_resetn),
        .trap(trap),

        .mem_valid(mem_valid),
        .mem_instr(mem_instr),
        .mem_ready(mem_ready),
        .mem_addr(mem_addr),
        .mem_wdata(mem_wdata),
        .mem_wstrb(mem_wstrb),
        .mem_rdata(mem_rdata),

        .mem_la_read(),
        .mem_la_write(),
        .mem_la_addr(),
        .mem_la_wdata(),
        .mem_la_wstrb(),

        .pcpi_valid(),
        .pcpi_insn(),
        .pcpi_rs1(),
        .pcpi_rs2(),
        .pcpi_wr(1'b0),
        .pcpi_rd(32'b0),
        .pcpi_wait(1'b0),
        .pcpi_ready(1'b0),

        .irq(32'b0),
        .eoi(),
        .trace_valid(),
        .trace_data()
    );

    // ------------------------------------------------------------------
    // Bus decode. MMIO and framebuffer accesses are answered here, one
    // cycle later; external memory accesses go to the cache.
    // ------------------------------------------------------------------
    wire is_ext  = mem_addr < EXT_BYTES;
    wire is_rd   = !mem_instr && mem_wstrb == 4'b0000;
    wire is_wr   = !mem_instr && mem_wstrb == 4'b1111;
    wire is_fb   = !mem_instr && mem_addr >= FB_BASE && mem_addr < FB_END;
    wire req     = cpu_run && mem_valid && !io_ready && !is_ext && !done &&
                   !bus_fault && !cpu_hold;

    assign key_pop = req && is_rd && mem_addr == KEY_ADDR;

    always_ff @(posedge clk) begin
        io_ready      <= 1'b0;
        console_valid <= 1'b0;
        frame_valid   <= 1'b0;
        fb_we         <= 1'b0;

        if (!cpu_resetn) begin
            io_rdata       <= 32'b0;
            console_data   <= 8'b0;
            done           <= 1'b0;
            exit_code      <= 32'b0;
            bus_fault      <= 1'b0;
            fault_addr     <= 32'b0;
            timer_hi_latch <= 32'b0;
            fb_addr        <= 16'b0;
            fb_wdata       <= 32'b0;
        end else if (req) begin
            io_rdata <= 32'b0;

            if (is_fb) begin
                io_ready <= 1'b1;
                if (mem_wstrb == 4'b1111) begin
                    fb_we    <= 1'b1;
                    fb_addr  <= mem_addr[17:2];
                    fb_wdata <= mem_wdata;
                end
            end else if (!mem_instr && mem_addr == CONSOLE_ADDR &&
                         (mem_wstrb == 4'b0001 || mem_wstrb == 4'b1111)) begin
                // Stall (no io_ready) while the console FIFO is full.
                if (console_ready && !console_valid) begin
                    io_ready      <= 1'b1;
                    console_valid <= 1'b1;
                    console_data  <= mem_wdata[7:0];
                end
            end else if (is_wr && mem_addr == EXIT_ADDR) begin
                io_ready  <= 1'b1;
                exit_code <= mem_wdata;
                done      <= 1'b1;
            end else if (is_rd && mem_addr == TIMER_LO_ADDR) begin
                io_ready       <= 1'b1;
                io_rdata       <= timer_cycles[31:0];
                timer_hi_latch <= timer_cycles[63:32];
            end else if (is_rd && mem_addr == TIMER_HI_ADDR) begin
                io_ready <= 1'b1;
                io_rdata <= timer_hi_latch;
            end else if (is_rd && mem_addr == KEY_ADDR) begin
                io_ready <= 1'b1;
                if (key_count != 5'd0)
                    io_rdata <= {1'b1, 22'b0, key_fifo[key_rd_ptr]};
            end else if (is_wr && mem_addr == FRAME_ADDR) begin
                io_ready    <= 1'b1;
                frame_valid <= 1'b1;
            end else if (is_rd && mem_addr == DISK_SIZE_ADDR) begin
                io_ready <= 1'b1;
                io_rdata <= disk_size;
            end else if (is_wr && mem_addr >= DISK_OFFSET_ADDR &&
                         mem_addr <= DISK_CMD_ADDR && mem_addr[1:0] == 2'b00) begin
                io_ready <= 1'b1;           // no disk on the board: ignored
            end else if (is_rd && mem_addr == DISK_CMD_ADDR) begin
                io_ready <= 1'b1;           // never busy
            end else begin
                bus_fault  <= 1'b1;
                fault_addr <= mem_addr;
            end
        end
    end

    // ------------------------------------------------------------------
    // External memory access from the CPU, through the cache.
    //
    // A new access starts only while the CPU runs and the loader does not
    // ask for the bus; once started (ext_busy) it is carried through even
    // if cpu_hold rises, because the CPU keeps mem_valid/addr/wdata stable
    // until c_ready. ext_busy is low exactly when the cache is idle.
    // ------------------------------------------------------------------
    wire cpu_ext = cpu_run && mem_valid && is_ext && !done && !bus_fault;
    wire c_valid = cpu_ext && (!cpu_hold || ext_busy);

    always_ff @(posedge clk) begin
        if (!rst_n)
            ext_busy <= 1'b0;
        else
            ext_busy <= c_valid && !c_ready;
    end

    logic        m_valid;
    logic [31:0] m_addr;
    logic [31:0] m_wdata;
    logic [3:0]  m_wstrb;
    logic        m_ready;

    assign m_ready = ext_ready && !ld_grant;

    generate
        if (CACHE_LINES > 0) begin : g_cache
            /* verilator lint_off UNUSEDSIGNAL */
            logic m_burst;          // sdram_ctrl has no burst mode
            /* verilator lint_on UNUSEDSIGNAL */

            cache #(
                .LINES(CACHE_LINES),
                .LINE_WORDS(CACHE_LINE_WORDS)
            ) u_cache (
                .clk(clk),
                .resetn(rst_n),
                // Nothing but the CPU writes external memory while it
                // runs; the loader only writes while the CPU is stopped.
                .invalidate(!cpu_run),
                .c_valid(c_valid),
                .c_addr(mem_addr),
                .c_wdata(mem_wdata),
                .c_wstrb(mem_wstrb),
                .c_ready(c_ready),
                .c_rdata(c_rdata),
                .m_valid(m_valid),
                .m_burst(m_burst),
                .m_addr(m_addr),
                .m_wdata(m_wdata),
                .m_wstrb(m_wstrb),
                .m_ready(m_ready),
                .m_rdata(ext_rdata)
            );
        end else begin : g_direct
            assign m_valid = c_valid;
            assign m_addr  = mem_addr;
            assign m_wdata = mem_wdata;
            assign m_wstrb = mem_wstrb;
            assign c_ready = m_ready;
            assign c_rdata = ext_rdata;
        end
    endgenerate

    // ------------------------------------------------------------------
    // External port mux (CPU side or loader).
    // ------------------------------------------------------------------
    /* verilator lint_off UNUSEDSIGNAL */
    wire [31:0] m_addr_unused = m_addr;     // [25:2] used; cache only sees is_ext
    /* verilator lint_on UNUSEDSIGNAL */

    always_comb begin
        if (ld_grant) begin
            ext_valid = ld_valid;
            ext_addr  = ld_addr;
            ext_wdata = ld_wdata;
            ext_wstrb = ld_wstrb;
        end else begin
            ext_valid = m_valid;
            ext_addr  = m_addr[25:2];
            ext_wdata = m_wdata;
            ext_wstrb = m_wstrb;
        end
    end

    assign ld_ready = ld_grant && ext_ready;
    assign ld_rdata = ext_rdata;

endmodule
