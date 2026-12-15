// Verilator testbench for uart_tx at 50 MHz / 115200 8N1.
// Decodes the tx line, checks every bit edge lands exactly on the baud
// grid (DIV = 434 clocks), the stop bit, the data, and FIFO overflow.
#include "Vuart_tx.h"
#include "verilated.h"
#include <cstdio>
#include <string>
#include <vector>

static Vuart_tx *dut;
static long cyc = 0;
static const long DIV = 434;           // round(50e6 / 115200)
static int errors = 0;
static std::vector<unsigned> rx;

// RX decoder state
static int prev_tx = 1;
static long frame_start = -1;
static unsigned shift = 0;
static bool decode = false;           // enabled once reset is released

static void tick()
{
    dut->clk = 1; dut->eval();
    cyc++;
    int tx = dut->tx;
    if (!decode) {
        // ignore the line until reset has been applied
    } else if (frame_start < 0) {
        if (prev_tx && !tx) { frame_start = cyc; shift = 0; }
    } else {
        long t = cyc - frame_start;
        if (tx != prev_tx && t % DIV != 0) {
            if (errors++ < 10) std::printf("FAIL: edge %ld clocks into frame (not on %ld grid)\n", t, DIV);
        }
        if (t % DIV == DIV / 2) {
            long bit = t / DIV;        // 0 start, 1..8 data, 9 stop
            if (bit == 0 && tx != 0) { std::printf("FAIL: bad start bit\n"); errors++; }
            else if (bit >= 1 && bit <= 8) shift |= (unsigned)tx << (bit - 1);
            else if (bit == 9) {
                if (tx != 1) { std::printf("FAIL: bad stop bit\n"); errors++; }
                rx.push_back(shift);
            }
        }
        if (t >= 9 * DIV + DIV / 2) frame_start = -1;
    }
    prev_tx = tx;
    dut->clk = 0; dut->eval();
}

int main(int argc, char **argv)
{
    Verilated::commandArgs(argc, argv);
    dut = new Vuart_tx;
    dut->rst = 1; dut->in_valid = 0;
    for (int i = 0; i < 5; i++) tick();
    dut->rst = 0;
    prev_tx = dut->tx;
    decode = true;
    for (int i = 0; i < 100; i++) tick();

    std::string msg = "DOOM on RISC-V\r\n";
    for (char c : msg) { dut->in_valid = 1; dut->in_data = (unsigned char)c; tick(); }
    dut->in_valid = 0;
    while (dut->busy) tick();
    for (int i = 0; i < 2 * DIV; i++) tick();
    std::string got;
    for (unsigned b : rx) got += (char)b;
    if (got != msg) { std::printf("FAIL: received \"%s\"\n", got.c_str()); errors++; }
    if (dut->overflow) { std::printf("FAIL: unexpected overflow\n"); errors++; }

    // Burst of 300 bytes in 300 cycles into a 256-entry FIFO: must overflow,
    // and what arrives must be an in-order prefix of the burst.
    rx.clear();
    for (int i = 0; i < 300; i++) { dut->in_valid = 1; dut->in_data = i & 0xff; tick(); }
    dut->in_valid = 0;
    while (dut->busy) tick();
    for (int i = 0; i < 2 * DIV; i++) tick();
    if (!dut->overflow) { std::printf("FAIL: overflow not flagged\n"); errors++; }
    if (rx.size() < 256 || rx.size() > 258) { std::printf("FAIL: burst delivered %zu bytes\n", rx.size()); errors++; }
    for (size_t i = 0; i < rx.size(); i++)
        if (rx[i] != (i & 0xff)) { std::printf("FAIL: burst byte %zu = %02x\n", i, rx[i]); errors++; break; }

    delete dut;
    if (errors) return 1;
    std::printf("PASS: uart_tx 115200 8N1 @50 MHz: bit time %ld clocks (%.1f baud, %.3f%% error), "
                "\"DOOM on RISC-V\\r\\n\" received, burst: %zu/300 bytes delivered in order, overflow flagged\n",
                DIV, 50e6 / DIV, (50e6 / DIV - 115200) / 115200 * 100, rx.size());
    return 0;
}
