// Test wrapper: xrgb_pack + fb_dualport as a board top would wire them.
module tb_fb_top #(
    parameter int PIX_W = 8
) (
    input  logic             wr_clk,
    input  logic             wr_en,
    input  logic [15:0]      wr_addr,
    input  logic [31:0]      wr_xrgb,
    input  logic             rd_clk,
    input  logic [15:0]      rd_addr,
    output logic [PIX_W-1:0] rd_data
);
    logic [PIX_W-1:0] pix;
    xrgb_pack #(.PIX_W(PIX_W)) u_pack (.xrgb(wr_xrgb), .pix);
    fb_dualport #(.PIX_W(PIX_W)) u_fb (
        .wr_clk, .wr_en, .wr_addr, .wr_data(pix),
        .rd_clk, .rd_addr, .rd_data
    );
endmodule
