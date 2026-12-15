// tb_de1soc_top.sv - Verilator wrapper around de1soc_top that resolves the
// bidirectional pins inside the model: DRAM_DQ is driven either by the FPGA
// or by the C++ SDRAM model (dq_model_en/dq_model), PS/2 lines are driven
// by the testbench, GPIO_0 and DRAM_DQ are visible as plain outputs.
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
    output logic [35:0] GPIO_0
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
endmodule
