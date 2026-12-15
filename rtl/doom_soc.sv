// DOOM system-on-chip for RTL simulation.
//
// PicoRV32 (RV32IM) with 16 MiB RAM, a 320 x 200 framebuffer, a 64-bit
// cycle timer, a keyboard event FIFO and a simple block-read "disk"
// interface. The disk copy itself is performed by the testbench, which
// stands in for an SD card or SPI flash controller.
module doom_soc (
    input  logic        clk,
    input  logic        resetn,

    output wire         trap,

    output logic        console_valid,
    output logic [7:0]  console_data,

    output logic        done,
    output logic [31:0] exit_code,

    output logic        bus_fault,
    output logic [31:0] fault_addr,

    // Frame presentation: pulses when firmware finishes a frame.
    output logic        frame_valid,

    // Keyboard events from the testbench: {pressed, key[7:0]}.
    input  logic        key_push,
    input  logic [8:0]  key_event,

    // Disk read request. The testbench copies disk_len bytes from
    // disk_offset in the image to RAM address disk_addr.
    output logic        disk_req,
    output logic [31:0] disk_offset,
    output logic [31:0] disk_addr,
    output logic [31:0] disk_len,
    input  logic [31:0] disk_size,

    output wire         mem_valid,
    output wire         mem_instr,
    output logic        mem_ready,
    output wire [31:0]  mem_addr,
    output wire [31:0]  mem_wdata,
    output wire [3:0]   mem_wstrb,
    output logic [31:0] mem_rdata
);

    localparam int RAM_WORDS = 4 * 1024 * 1024;     // 16 MiB
    localparam logic [31:0] RAM_BYTES = 32'h0100_0000;

    localparam logic [31:0] CONSOLE_ADDR  = 32'h1000_0000;
    localparam logic [31:0] EXIT_ADDR     = 32'h1000_0004;
    localparam logic [31:0] TIMER_LO_ADDR = 32'h1000_0008;
    localparam logic [31:0] TIMER_HI_ADDR = 32'h1000_000C;
    localparam logic [31:0] KEY_ADDR      = 32'h1000_0010;
    localparam logic [31:0] FRAME_ADDR    = 32'h1000_0014;
    localparam logic [31:0] DISK_SIZE_ADDR   = 32'h1000_0020;
    localparam logic [31:0] DISK_OFFSET_ADDR = 32'h1000_0024;
    localparam logic [31:0] DISK_ADDR_ADDR   = 32'h1000_0028;
    localparam logic [31:0] DISK_LEN_ADDR    = 32'h1000_002C;
    localparam logic [31:0] DISK_CMD_ADDR    = 32'h1000_0030;

    localparam logic [31:0] FB_BASE = 32'h2000_0000;
    localparam logic [31:0] FB_END  = 32'h2004_0000;  // 256 KiB window

    logic [31:0] ram [0:RAM_WORDS-1] /*verilator public_flat_rw*/;
    logic [31:0] framebuffer [0:65535] /*verilator public_flat_rw*/;

    // 64-bit cycle timer; the high word is latched when the low word is read.
    logic [63:0] timer_cycles;
    logic [31:0] timer_hi_latch;

    always_ff @(posedge clk) begin
        if (!resetn)
            timer_cycles <= 64'd0;
        else
            timer_cycles <= timer_cycles + 64'd1;
    end

    // Keyboard FIFO, 16 entries.
    logic [8:0] key_fifo [0:15];
    logic [3:0] key_wr_ptr;
    logic [3:0] key_rd_ptr;
    logic [4:0] key_count;
    logic       key_pop;

    always_ff @(posedge clk) begin
        if (!resetn) begin
            key_wr_ptr <= 4'd0;
            key_rd_ptr <= 4'd0;
            key_count  <= 5'd0;
        end
        else begin
            logic do_push;
            logic do_pop;
            do_push = key_push && key_count != 5'd16;
            do_pop  = key_pop && key_count != 5'd0;

            if (do_push) begin
                key_fifo[key_wr_ptr] <= key_event;
                key_wr_ptr <= key_wr_ptr + 4'd1;
            end
            if (do_pop)
                key_rd_ptr <= key_rd_ptr + 4'd1;

            if (do_push && !do_pop)
                key_count <= key_count + 5'd1;
            else if (do_pop && !do_push)
                key_count <= key_count - 5'd1;
        end
    end

    picorv32 #(
        .PROGADDR_RESET(32'h0000_0000),
        .STACKADDR(RAM_BYTES),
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
        .resetn(resetn),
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

    wire is_io_read  = mem_valid && !mem_ready && !mem_instr && mem_wstrb == 4'b0000;
    wire is_io_write = mem_valid && !mem_ready && !mem_instr && mem_wstrb == 4'b1111;

    assign key_pop = is_io_read && mem_addr == KEY_ADDR && !done && !bus_fault;

    always_ff @(posedge clk) begin
        mem_ready <= 1'b0;
        console_valid <= 1'b0;
        frame_valid <= 1'b0;
        disk_req <= 1'b0;

        if (!resetn) begin
            mem_rdata <= 32'b0;
            console_data <= 8'b0;
            done <= 1'b0;
            exit_code <= 32'b0;
            bus_fault <= 1'b0;
            fault_addr <= 32'b0;
            timer_hi_latch <= 32'b0;
            disk_offset <= 32'b0;
            disk_addr <= 32'b0;
            disk_len <= 32'b0;
        end
        else if (mem_valid && !mem_ready && !done && !bus_fault) begin
            mem_ready <= 1'b1;
            mem_rdata <= 32'b0;

            if (mem_addr < RAM_BYTES) begin
                mem_rdata <= ram[mem_addr[23:2]];

                for (int lane = 0; lane < 4; lane++) begin
                    if (mem_wstrb[lane])
                        ram[mem_addr[23:2]][lane*8 +: 8]
                            <= mem_wdata[lane*8 +: 8];
                end
            end
            else if (!mem_instr && mem_addr >= FB_BASE && mem_addr < FB_END) begin
                mem_rdata <= framebuffer[mem_addr[17:2]];

                for (int lane = 0; lane < 4; lane++) begin
                    if (mem_wstrb[lane])
                        framebuffer[mem_addr[17:2]][lane*8 +: 8]
                            <= mem_wdata[lane*8 +: 8];
                end
            end
            else if (!mem_instr && mem_addr == CONSOLE_ADDR &&
                     (mem_wstrb == 4'b0001 || mem_wstrb == 4'b1111)) begin
                console_data <= mem_wdata[7:0];
                console_valid <= 1'b1;
            end
            else if (is_io_write && mem_addr == EXIT_ADDR) begin
                exit_code <= mem_wdata;
                done <= 1'b1;
            end
            else if (is_io_read && mem_addr == TIMER_LO_ADDR) begin
                mem_rdata <= timer_cycles[31:0];
                timer_hi_latch <= timer_cycles[63:32];
            end
            else if (is_io_read && mem_addr == TIMER_HI_ADDR) begin
                mem_rdata <= timer_hi_latch;
            end
            else if (is_io_read && mem_addr == KEY_ADDR) begin
                if (key_count != 5'd0)
                    mem_rdata <= {1'b1, 22'b0, key_fifo[key_rd_ptr]};
            end
            else if (is_io_write && mem_addr == FRAME_ADDR) begin
                frame_valid <= 1'b1;
            end
            else if (is_io_read && mem_addr == DISK_SIZE_ADDR) begin
                mem_rdata <= disk_size;
            end
            else if (is_io_write && mem_addr == DISK_OFFSET_ADDR) begin
                disk_offset <= mem_wdata;
            end
            else if (is_io_write && mem_addr == DISK_ADDR_ADDR) begin
                disk_addr <= mem_wdata;
            end
            else if (is_io_write && mem_addr == DISK_LEN_ADDR) begin
                disk_len <= mem_wdata;
            end
            else if (is_io_write && mem_addr == DISK_CMD_ADDR) begin
                disk_req <= 1'b1;
            end
            else if (is_io_read && mem_addr == DISK_CMD_ADDR) begin
                mem_rdata <= 32'b0;     // never busy: the copy is immediate
            end
            else begin
                bus_fault <= 1'b1;
                fault_addr <= mem_addr;
            end
        end
    end

endmodule
