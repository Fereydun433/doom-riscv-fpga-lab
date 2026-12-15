// xrgb_pack.sv - convert a 32-bit 0x00RRGGBB pixel (what doomgeneric writes
// into the 0x2000_0000 framebuffer window) into the PIX_W storage format
// used by fb_dualport / vga_scanout. Purely combinational.
//    8 = RGB332, 12 = RGB444, 16 = RGB565, 24 = RGB888
module xrgb_pack #(
    parameter int PIX_W = 8
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0]      xrgb,   // bits [31:24] ignored
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [PIX_W-1:0] pix
);
    // Low colour bits are intentionally dropped for narrow formats.
    /* verilator lint_off UNUSEDSIGNAL */
    logic [7:0] r, g, b;
    /* verilator lint_on UNUSEDSIGNAL */
    assign r = xrgb[23:16];
    assign g = xrgb[15:8];
    assign b = xrgb[7:0];

    generate
        if (PIX_W == 8) begin : g_rgb332
            assign pix = {r[7:5], g[7:5], b[7:6]};
        end else if (PIX_W == 12) begin : g_rgb444
            assign pix = {r[7:4], g[7:4], b[7:4]};
        end else if (PIX_W == 16) begin : g_rgb565
            assign pix = {r[7:3], g[7:2], b[7:3]};
        end else if (PIX_W == 24) begin : g_rgb888
            assign pix = {r, g, b};
        end else begin : g_bad
            $error("xrgb_pack: PIX_W must be 8, 12, 16 or 24");
        end
    endgenerate
endmodule
