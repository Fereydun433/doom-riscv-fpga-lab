// vga_scanout.sv - 640x480@60 Hz VGA timing generator that shows a 320x200
// framebuffer scaled 2x in both directions. 640x400 image lines are centred
// vertically (40 black lines above and below = letterbox).
//
// Clock: pix_clk = 25.175 MHz nominal; 25.000 MHz works on every monitor
// tried in practice (59.5 Hz refresh) and is easy to make from 100/50 MHz.
//
// Framebuffer read port: fb_addr is driven from registered counters; the
// RAM must return fb_data exactly one pix_clk later (fb_dualport does).
// All video outputs are registered and delayed by 2 clocks relative to the
// internal counters; sync and data are delayed equally, so timing is exact.
//
// Pixel formats (PIX_W): 8=RGB332, 12=RGB444, 16=RGB565, 24=RGB888.
// Output: BPC bits per channel (4 for Basys 3 / Nexys A7 / DE10-Lite VGA,
// 8 for DE1-SoC ADV7123 DAC or an HDMI/DVI encoder).
module vga_scanout #(
    parameter int PIX_W  = 8,
    parameter int BPC    = 4,
    parameter int FB_W   = 320,
    parameter int FB_H   = 200,
    parameter int ADDR_W = $clog2(FB_W * FB_H),
    // 640x480@60 (VESA DMT / industry standard), sync active low.
    parameter int H_ACTIVE = 640,
    parameter int H_FP     = 16,
    parameter int H_SYNC   = 96,
    parameter int H_BP     = 48,
    parameter int V_ACTIVE = 480,
    parameter int V_FP     = 10,
    parameter int V_SYNC   = 2,
    parameter int V_BP     = 33,
    parameter bit SYNC_ACTIVE_HIGH = 1'b0
) (
    input  logic              pix_clk,
    input  logic              rst,        // synchronous, active high, pix_clk domain

    output logic [ADDR_W-1:0] fb_addr,
    input  logic [PIX_W-1:0]  fb_data,

    output logic [BPC-1:0]    vga_r,
    output logic [BPC-1:0]    vga_g,
    output logic [BPC-1:0]    vga_b,
    output logic              vga_hs,
    output logic              vga_vs,
    output logic              de,         // active video (640x480 area)
    output logic [9:0]        pix_x,      // screen coordinates aligned with RGB
    output logic [9:0]        pix_y,
    output logic              vblank,     // level, aligned with RGB outputs
    output logic              frame_start // 1-cycle pulse at first pixel of a frame
);
    localparam int H_TOTAL = H_ACTIVE + H_FP + H_SYNC + H_BP;   // 800
    localparam int V_TOTAL = V_ACTIVE + V_FP + V_SYNC + V_BP;   // 525
    localparam int IMG_W   = FB_W * 2;                          // 640
    localparam int IMG_H   = FB_H * 2;                          // 400
    localparam int IMG_X0  = (H_ACTIVE - IMG_W) / 2;            // 0
    localparam int IMG_Y0  = (V_ACTIVE - IMG_H) / 2;            // 40

    // ---------------------------------------------------------------- stage 0
    logic [9:0] hcnt, vcnt;

    always_ff @(posedge pix_clk) begin
        if (rst) begin
            hcnt <= 10'd0;
            vcnt <= 10'd0;
        end else if (int'(hcnt) == H_TOTAL - 1) begin
            hcnt <= 10'd0;
            vcnt <= (int'(vcnt) == V_TOTAL - 1) ? 10'd0 : vcnt + 10'd1;
        end else begin
            hcnt <= hcnt + 10'd1;
        end
    end

    logic       s0_de, s0_hs, s0_vs, s0_img;
    // Position relative to the image origin; bit 0 is dropped by the 2x scale.
    /* verilator lint_off UNUSEDSIGNAL */
    logic [9:0] s0_ix, s0_iy;
    /* verilator lint_on UNUSEDSIGNAL */

    always_comb begin
        s0_de  = int'(hcnt) < H_ACTIVE && int'(vcnt) < V_ACTIVE;
        s0_hs  = int'(hcnt) >= H_ACTIVE + H_FP && int'(hcnt) < H_ACTIVE + H_FP + H_SYNC;
        s0_vs  = int'(vcnt) >= V_ACTIVE + V_FP && int'(vcnt) < V_ACTIVE + V_FP + V_SYNC;
        s0_img = int'(hcnt) >= IMG_X0 && int'(hcnt) < IMG_X0 + IMG_W &&
                 int'(vcnt) >= IMG_Y0 && int'(vcnt) < IMG_Y0 + IMG_H;
        s0_ix  = hcnt - 10'(IMG_X0);
        s0_iy  = vcnt - 10'(IMG_Y0);
    end

    // Framebuffer address = (iy/2) * FB_W + ix/2. Outside the image area the
    // address is don't-care (the data is masked to black below).
    logic [ADDR_W-1:0] row_base;
    assign row_base = ADDR_W'(int'(s0_iy[9:1]) * FB_W);
    assign fb_addr  = s0_img ? row_base + ADDR_W'(s0_ix[9:1]) : '0;

    // ---------------------------------------------------------------- stage 1
    logic       s1_de, s1_hs, s1_vs, s1_img, s1_vb, s1_fs;
    logic [9:0] s1_x, s1_y;

    always_ff @(posedge pix_clk) begin
        if (rst) begin
            {s1_de, s1_hs, s1_vs, s1_img, s1_vb, s1_fs} <= '0;
            s1_x <= '0;
            s1_y <= '0;
        end else begin
            s1_de  <= s0_de;
            s1_hs  <= s0_hs;
            s1_vs  <= s0_vs;
            s1_img <= s0_img;
            s1_vb  <= int'(vcnt) >= V_ACTIVE;
            s1_fs  <= hcnt == 10'd0 && vcnt == 10'd0;
            s1_x   <= hcnt;
            s1_y   <= vcnt;
        end
    end

    // Expand stored pixel (fb_data, valid in stage 1) to 8 bits per channel.
    // Only the top BPC bits of each expanded channel are used.
    /* verilator lint_off UNUSEDSIGNAL */
    logic [7:0] r8, g8, b8;
    /* verilator lint_on UNUSEDSIGNAL */
    generate
        if (PIX_W == 8) begin : g_rgb332
            assign r8 = {fb_data[7:5], fb_data[7:5], fb_data[7:6]};
            assign g8 = {fb_data[4:2], fb_data[4:2], fb_data[4:3]};
            assign b8 = {4{fb_data[1:0]}};
        end else if (PIX_W == 12) begin : g_rgb444
            assign r8 = {2{fb_data[11:8]}};
            assign g8 = {2{fb_data[7:4]}};
            assign b8 = {2{fb_data[3:0]}};
        end else if (PIX_W == 16) begin : g_rgb565
            assign r8 = {fb_data[15:11], fb_data[15:13]};
            assign g8 = {fb_data[10:5], fb_data[10:9]};
            assign b8 = {fb_data[4:0], fb_data[4:2]};
        end else if (PIX_W == 24) begin : g_rgb888
            assign r8 = fb_data[23:16];
            assign g8 = fb_data[15:8];
            assign b8 = fb_data[7:0];
        end else begin : g_bad
            $error("vga_scanout: PIX_W must be 8, 12, 16 or 24");
        end
        if (BPC < 1 || BPC > 8) begin : g_bad_bpc
            $error("vga_scanout: BPC must be 1..8");
        end
    endgenerate

    // ---------------------------------------------------------------- stage 2
    always_ff @(posedge pix_clk) begin
        if (rst) begin
            vga_r <= '0;
            vga_g <= '0;
            vga_b <= '0;
            vga_hs <= ~SYNC_ACTIVE_HIGH;
            vga_vs <= ~SYNC_ACTIVE_HIGH;
            de <= 1'b0;
            pix_x <= '0;
            pix_y <= '0;
            vblank <= 1'b0;
            frame_start <= 1'b0;
        end else begin
            vga_r <= s1_img ? r8[7 -: BPC] : '0;
            vga_g <= s1_img ? g8[7 -: BPC] : '0;
            vga_b <= s1_img ? b8[7 -: BPC] : '0;
            vga_hs <= s1_hs ^ ~SYNC_ACTIVE_HIGH;
            vga_vs <= s1_vs ^ ~SYNC_ACTIVE_HIGH;
            de <= s1_de;
            pix_x <= s1_x;
            pix_y <= s1_y;
            vblank <= s1_vb;
            frame_start <= s1_fs;
        end
    end
endmodule
