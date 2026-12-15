// tb_de1soc_top.sv - Verilator wrapper around de1soc_top that resolves the
// bidirectional pins inside the model: DRAM_DQ is driven either by the FPGA
// or by the C++ SDRAM model (dq_model_en/dq_model), PS/2 lines are driven
// by the testbench, GPIO_0 and DRAM_DQ are visible as plain outputs.
// DBG_* expose the CPU bus inside doom_core (for the memory shadow check
// in tb_de1soc_doom.cpp) and the frame-presented pulse; they are probes
// only and do not exist on the board.
module tb_de1soc_top (
    input  logic        CLOCK_50,
    input  logic [3:0]  KEY,
    input  logic [9:0]  SW,
    output logic [9:0]  LEDR,
    output logic [6:0]  HEX0, HEX1, HEX2, HEX3, HEX4, HEX5,
    output logic [7:0]  VGA_R, VGA_G, VGA_B,
    output logic        VGA_CLK, VGA_BLANK_N, VGA_SYNC_N, VGA_HS, VGA_VS,
    input  logic        PS2_CLK,
    input  logic        PS2_DAT,
    output logic [12:0] DRAM_ADDR,
    output logic [1:0]  DRAM_BA,
    output logic        DRAM_CAS_N, DRAM_CKE, DRAM_CLK, DRAM_CS_N,
    output logic        DRAM_LDQM, DRAM_RAS_N, DRAM_UDQM, DRAM_WE_N,
    output logic [15:0] DRAM_DQ,        // resolved bus value
    output logic        DRAM_DQ_OE,     // FPGA drives DQ
    input  logic        dq_model_en,
    input  logic [15:0] dq_model,
    output logic [35:0] GPIO_0,
    output logic        DBG_MEM_VALID,
    output logic        DBG_MEM_INSTR,
    output logic        DBG_MEM_READY,
    output logic [31:0] DBG_MEM_ADDR,
    output logic [31:0] DBG_MEM_WDATA,
    output logic [3:0]  DBG_MEM_WSTRB,
    output logic [31:0] DBG_MEM_RDATA,
    output logic        DBG_FRAME_VALID
);
    wire [15:0] dq;
    wire        ps2_clk_w, ps2_dat_w;
    wire [35:0] gpio;

    assign dq        = dq_model_en ? dq_model : 16'hzzzz;
    assign ps2_clk_w = PS2_CLK;     // keyboard -> FPGA only
    assign ps2_dat_w = PS2_DAT;
    assign DRAM_DQ   = dq;
    assign GPIO_0    = gpio;

    de1soc_top dut (
        .CLOCK_50, .KEY, .SW, .LEDR, .HEX0, .HEX1, .HEX2, .HEX3, .HEX4, .HEX5,
        .VGA_R, .VGA_G, .VGA_B, .VGA_CLK, .VGA_BLANK_N, .VGA_SYNC_N, .VGA_HS, .VGA_VS,
        .PS2_CLK(ps2_clk_w), .PS2_DAT(ps2_dat_w),
        .DRAM_ADDR, .DRAM_BA, .DRAM_CAS_N, .DRAM_CKE, .DRAM_CLK, .DRAM_CS_N,
        .DRAM_DQ(dq), .DRAM_LDQM, .DRAM_RAS_N, .DRAM_UDQM, .DRAM_WE_N,
        .GPIO_0(gpio)
    );

    assign DRAM_DQ_OE = dut.sdram_dq_oe;

    assign DBG_MEM_VALID   = dut.u_core.mem_valid;
    assign DBG_MEM_INSTR   = dut.u_core.mem_instr;
    assign DBG_MEM_READY   = dut.u_core.mem_ready;
    assign DBG_MEM_ADDR    = dut.u_core.mem_addr;
    assign DBG_MEM_WDATA   = dut.u_core.mem_wdata;
    assign DBG_MEM_WSTRB   = dut.u_core.mem_wstrb;
    assign DBG_MEM_RDATA   = dut.u_core.mem_rdata;
    assign DBG_FRAME_VALID = dut.frame_valid;
endmodule
