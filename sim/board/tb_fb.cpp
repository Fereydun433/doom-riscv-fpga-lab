// Verilator testbench for fb_dualport + xrgb_pack: writes 64000 XRGB8888
// pixels on one clock, reads them back as RGB332 on an unrelated clock and
// checks the 1-cycle read latency.
#include "Vtb_fb_top.h"
#include "verilated.h"
#include <cstdio>

static unsigned xrgb(unsigned a) { return ((a * 2654435761u) ^ (a << 7)) & 0xffffffu; }
static unsigned rgb332(unsigned v) { return (((v >> 21) & 7) << 5) | (((v >> 13) & 7) << 2) | ((v >> 6) & 3); }

int main(int argc, char **argv)
{
    Verilated::commandArgs(argc, argv);
    Vtb_fb_top dut;
    const unsigned N = 320 * 200;
    int errors = 0;
    unsigned waddr = 0, raddr = 0, checked = 0;
    bool reading = false;
    long t = 0;
    // wr_clk half period 10, rd_clk half period 13 (asynchronous ratio)
    dut.wr_clk = 0; dut.rd_clk = 0; dut.wr_en = 0; dut.eval();
    while (checked < N) {
        t++;
        if (t % 10 == 0) {
            dut.wr_clk = !dut.wr_clk;
            if (dut.wr_clk) {
                dut.eval();                         // edge samples current inputs
                if (waddr < N) { dut.wr_en = 1; dut.wr_addr = waddr; dut.wr_xrgb = xrgb(waddr) | 0xff000000u; waddr++; }
                else { dut.wr_en = 0; reading = true; }
            }
        }
        if (t % 13 == 0) {
            dut.rd_clk = !dut.rd_clk;
            if (dut.rd_clk && reading) {
                unsigned sampled = dut.rd_addr;
                dut.eval();
                if (raddr > 0) {
                    unsigned exp = rgb332(xrgb(sampled));
                    if (dut.rd_data != exp && errors++ < 10)
                        std::printf("FAIL: addr %u got %02x exp %02x\n", sampled, dut.rd_data, exp);
                    checked++;
                }
                dut.rd_addr = raddr < N ? raddr : 0;
                raddr++;
                if (raddr > N) break;
            }
        }
        dut.eval();
    }
    dut.final();
    if (errors || checked != N) { std::printf("FAIL: fb_dualport %d errors, %u checked\n", errors, checked); return 1; }
    std::printf("PASS: fb_dualport+xrgb_pack: %u pixels written (wr_clk) and read back as RGB332 (rd_clk), 1-cycle latency\n", checked);
    return 0;
}
