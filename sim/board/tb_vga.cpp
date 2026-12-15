// Verilator testbench for rtl/board/vga_scanout.sv (PIX_W=8 RGB332, BPC=4).
// Models a 1-cycle-latency framebuffer and checks 640x480@60 timing,
// sync pulse widths/positions, letterboxing and 2x pixel scaling.
#include "Vvga_scanout.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>

static int errors = 0;
#define CHECK(cond, ...) do { if (!(cond)) { if (errors < 20) { std::printf("FAIL: " __VA_ARGS__); std::printf("\n"); } errors++; } } while (0)

static unsigned pattern(unsigned addr) { return (addr * 37u + (addr >> 8)) & 0xffu; }
static unsigned expand3(unsigned v) { return ((v << 5) | (v << 2) | (v >> 1)) & 0xff; }
static unsigned expand2(unsigned v) { return v * 0x55u; }

int main(int argc, char **argv)
{
    Verilated::commandArgs(argc, argv);
    Vvga_scanout dut;
    dut.rst = 1; dut.fb_data = 0; dut.pix_clk = 0; dut.eval();
    for (int i = 0; i < 4; i++) { dut.pix_clk = 1; dut.eval(); dut.pix_clk = 0; dut.eval(); }
    dut.rst = 0; dut.eval();

    const long H_TOTAL = 800, V_TOTAL = 525;
    long cyc = 0, frames = 0;
    bool started = false;
    // per-line / per-frame measurements
    long de_run = 0, hs_run = 0, vs_run = 0;
    long last_de_fall = -1, last_hs_fall = -1, last_hs_rise = -1, last_vs_fall = -1;
    long de_lines = 0, img_pixels = 0, lines_checked = 0, hs_pulses = 0;
    int prev_de = 0, prev_hs = 1, prev_vs = 1;

    while (frames < 3) {
        unsigned addr = dut.fb_addr;           // sampled at the rising edge
        dut.pix_clk = 1; dut.eval();
        dut.fb_data = pattern(addr);           // RAM output after 1 clock
        dut.eval();
        cyc++;

        int de = dut.de, hs = dut.vga_hs, vs = dut.vga_vs;
        if (dut.frame_start) {
            if (started) {
                frames++;
                if (frames >= 2) {
                    CHECK(de_lines == 480, "active lines per frame = %ld", de_lines);
                    CHECK(img_pixels == 640 * 400, "image pixels per frame = %ld", img_pixels);
                }
            }
            started = true;
            de_lines = 0; img_pixels = 0;
            CHECK(dut.pix_x == 0 && dut.pix_y == 0, "frame_start at %u,%u", dut.pix_x, dut.pix_y);
        }
        if (started) {
            unsigned x = dut.pix_x, y = dut.pix_y;
            // pixel content
            unsigned r = dut.vga_r, g = dut.vga_g, b = dut.vga_b;
            if (de && y >= 40 && y < 440) {
                unsigned p = pattern(((y - 40) / 2) * 320 + x / 2);
                unsigned er = expand3(p >> 5) >> 4, eg = expand3((p >> 2) & 7) >> 4, eb = expand2(p & 3) >> 4;
                CHECK(r == er && g == eg && b == eb, "pixel %u,%u got %x%x%x exp %x%x%x", x, y, r, g, b, er, eg, eb);
                img_pixels++;
            } else {
                CHECK(r == 0 && g == 0 && b == 0, "border pixel %u,%u not black", x, y);
            }
            CHECK(de == (x < 640 && y < 480), "de mismatch at %u,%u", x, y);
            CHECK(dut.vblank == (y >= 480), "vblank mismatch at y=%u", y);

            // edges
            if (de && !prev_de) { de_run = 0; if (y >= 1 && y < 480 && last_hs_rise >= 0) CHECK(cyc - last_hs_rise == 48, "back porch %ld", cyc - last_hs_rise); }
            if (!de && prev_de) { CHECK(de_run == 640, "de width %ld", de_run); last_de_fall = cyc; de_lines++; }
            if (!hs && prev_hs) {
                if (last_hs_fall >= 0) CHECK(cyc - last_hs_fall == H_TOTAL, "hsync period %ld", cyc - last_hs_fall);
                if (y < 480) CHECK(cyc - last_de_fall == 16, "front porch %ld", cyc - last_de_fall);
                CHECK(x == 656, "hsync starts at x=%u", x);
                last_hs_fall = cyc; hs_run = 0; hs_pulses++;
            }
            if (hs && !prev_hs) { CHECK(hs_run == 96, "hsync width %ld", hs_run); last_hs_rise = cyc; }
            if (!vs && prev_vs) {
                if (last_vs_fall >= 0) CHECK(cyc - last_vs_fall == H_TOTAL * V_TOTAL, "vsync period %ld", cyc - last_vs_fall);
                CHECK(y == 490 && x == 0, "vsync starts at %u,%u", x, y);
                last_vs_fall = cyc; vs_run = 0;
            }
            if (vs && !prev_vs) CHECK(vs_run == 2 * H_TOTAL, "vsync width %ld", vs_run);
            if (de) de_run++;
            if (!hs) hs_run++;
            if (!vs) vs_run++;
            lines_checked = hs_pulses;
        }
        prev_de = de; prev_hs = hs; prev_vs = vs;
        dut.pix_clk = 0; dut.eval();
        if (cyc > 3 * H_TOTAL * V_TOTAL + 10000) { std::printf("FAIL: frame_start not seen\n"); return 1; }
    }
    dut.final();
    if (errors) { std::printf("FAIL: vga_scanout %d errors\n", errors); return 1; }
    std::printf("PASS: vga_scanout 640x480@60: 800x525 total, hsync 96 (fp 16, bp 48), vsync 2 lines @490, "
                "480 active lines, 640x400 letterboxed 2x image verified, %ld lines, %ld cycles\n", lines_checked, cyc);
    return 0;
}
