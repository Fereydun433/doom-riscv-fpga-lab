// fb_dualport.sv - inferable simple dual-port, dual-clock framebuffer RAM.
//
// Write port: CPU side, clocked by wr_clk (system clock).
// Read port : video side, clocked by rd_clk (pixel clock), registered read
//             data (1-cycle latency), which maps onto Xilinx RAMB36/RAMB18,
//             Intel M9K/M10K and Lattice EBR without vendor primitives.
//
// DEPTH defaults to 320 x 200 = 64000 pixels. PIX_W selects the stored
// pixel format (see xrgb_pack.sv / vga_scanout.sv):
//    8 = RGB332  (recommended, 512 000 bits)
//   12 = RGB444  (768 000 bits)
//   16 = RGB565  (1 024 000 bits)
//   24 = RGB888  (1 536 000 bits)
// Storing a palette index (PIX_W = 8) plus a 256-entry palette RAM gives
// exact DOOM colours for the same 8-bit cost.
module fb_dualport #(
    parameter int PIX_W = 8,
    parameter int DEPTH = 320 * 200,
    parameter int ADDR_W = $clog2(DEPTH)
) (
    input  logic              wr_clk,
    input  logic              wr_en,
    input  logic [ADDR_W-1:0] wr_addr,
    input  logic [PIX_W-1:0]  wr_data,

    input  logic              rd_clk,
    input  logic [ADDR_W-1:0] rd_addr,
    output logic [PIX_W-1:0]  rd_data
);
    (* ram_style = "block" *) logic [PIX_W-1:0] mem [0:DEPTH-1];

    always_ff @(posedge wr_clk) begin
        if (wr_en && 32'(wr_addr) < DEPTH)
            mem[wr_addr] <= wr_data;
    end

    always_ff @(posedge rd_clk) begin
        rd_data <= mem[rd_addr];
    end
endmodule
