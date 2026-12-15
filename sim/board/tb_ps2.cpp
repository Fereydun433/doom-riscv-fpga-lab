// Verilator testbench for ps2_keyboard (ps2_rx + ps2_doom_keys) at 50 MHz.
// Drives real PS/2 frames (12.5 kHz bit clock, odd parity), including E0
// extended codes, F0 break codes, the E1 Pause sequence, Print Screen fake
// shifts, glitches on the clock line, a parity error and a truncated frame.
#include "Vps2_keyboard.h"
#include "verilated.h"
#include <cstdio>
#include <vector>

static Vps2_keyboard *dut;
static std::vector<unsigned> events;
static long frame_errors = 0;

static void tick(long n = 1)
{
    for (long i = 0; i < n; i++) {
        dut->clk = 1; dut->eval();
        if (dut->key_push) events.push_back(dut->key_event);
        if (dut->frame_error) frame_errors++;
        dut->clk = 0; dut->eval();
    }
}

static const long HALF = 2000;   // 40 us at 50 MHz -> 12.5 kHz PS/2 clock

static void send_bits(const std::vector<int> &bits, bool glitch)
{
    for (size_t i = 0; i < bits.size(); i++) {
        dut->ps2_data = bits[i];
        tick(HALF / 2);
        if (glitch) {                     // 60 ns spike on ps2_clk while high
            dut->ps2_clk = 0; tick(3); dut->ps2_clk = 1;
        }
        tick(HALF / 2);
        dut->ps2_clk = 0; tick(HALF);     // host samples on this falling edge
        dut->ps2_clk = 1;
    }
    dut->ps2_data = 1;
    tick(HALF * 3);                       // inter-byte gap
}

static void send_byte(unsigned b, bool bad_parity = false, bool glitch = false)
{
    std::vector<int> bits{0};
    int ones = 0;
    for (int i = 0; i < 8; i++) { int v = (b >> i) & 1; bits.push_back(v); ones += v; }
    int parity = (ones % 2 == 0) ? 1 : 0;  // odd parity
    bits.push_back(bad_parity ? !parity : parity);
    bits.push_back(1);
    send_bits(bits, glitch);
}

static void send(std::initializer_list<unsigned> bytes) { for (unsigned b : bytes) send_byte(b); }

int main(int argc, char **argv)
{
    Verilated::commandArgs(argc, argv);
    dut = new Vps2_keyboard;
    dut->ps2_clk = 1; dut->ps2_data = 1; dut->rst = 1;
    tick(10);
    dut->rst = 0;
    tick(100);

    const unsigned P = 0x100;   // pressed flag
    std::vector<unsigned> expected;

    send({0xAA});                      expected.insert(expected.end(), {});              // BAT OK ignored
    send({0xE0, 0x75});                expected.push_back(P | 0xAD);                     // up press
    send({0xE0, 0xF0, 0x75});          expected.push_back(0xAD);                         // up release
    send({0xE0, 0x6B, 0xE0, 0x74});    expected.insert(expected.end(), {P | 0xAC, P | 0xAE});
    send({0xE0, 0x72});                expected.push_back(P | 0xAF);                     // down
    send({0x14});                      expected.push_back(P | 0xA3);                     // lctrl = fire
    send({0xF0, 0x14});                expected.push_back(0xA3);
    send({0xE0, 0x14});                expected.push_back(P | 0xA3);                     // rctrl = fire
    send({0xE0, 0xF0, 0x14});          expected.push_back(0xA3);
    send({0x29, 0xF0, 0x29});          expected.insert(expected.end(), {P | 0xA2, 0xA2}); // space = use
    send({0x12});                      expected.push_back(P | 0xB6);                     // lshift
    send({0x59});                      expected.push_back(P | 0xB6);                     // rshift
    send({0x11});                      expected.push_back(P | 0xB8);                     // lalt
    send({0xE0, 0x11});                expected.push_back(P | 0xB8);                     // ralt
    send({0x5A});                      expected.push_back(P | 13);                       // enter
    send({0x76, 0xF0, 0x76});          expected.insert(expected.end(), {P | 27, 27});   // esc
    send({0x35});                      expected.push_back(P | 'y');
    send({0x31});                      expected.push_back(P | 'n');
    send({0x16, 0x1E, 0x26, 0x25, 0x2E, 0x36, 0x3D});
    for (char c = '1'; c <= '7'; c++) expected.push_back(P | (unsigned)c);
    send({0x0D});                      expected.push_back(P | 9);                        // tab
    send({0x1C, 0xF0, 0x1C});                                                            // 'a': unmapped
    send({0xE1, 0x14, 0x77, 0xE1, 0xF0, 0x14, 0xF0, 0x77});                              // Pause: ignored
    send({0xE0, 0x12, 0xE0, 0x7C});                                                      // PrtScr make: ignored
    send({0xE0, 0xF0, 0x7C, 0xE0, 0xF0, 0x12});                                          // PrtScr break: ignored

    // Parity error: byte dropped, frame_error pulses.
    send_byte(0x29, true);
    // Truncated frame (start + 3 bits), then >200 us silence, then a good frame.
    send_bits({0, 1, 0, 1}, false);
    tick(50 * 300);
    send({0x29});                      expected.push_back(P | 0xA2);
    // Clock-line glitches must be filtered out.
    send_byte(0xE0, false, true);
    send_byte(0x75, false, true);      expected.push_back(P | 0xAD);

    int errors = 0;
    if (events.size() != expected.size()) {
        std::printf("FAIL: got %zu events, expected %zu\n", events.size(), expected.size());
        errors++;
    }
    for (size_t i = 0; i < events.size() && i < expected.size(); i++) {
        if (events[i] != expected[i]) {
            std::printf("FAIL: event %zu got %03x expected %03x\n", i, events[i], expected[i]);
            errors++;
        }
    }
    if (frame_errors != 1) { std::printf("FAIL: frame_error pulses = %ld (expected 1)\n", frame_errors); errors++; }
    delete dut;
    if (errors) return 1;
    std::printf("PASS: ps2_keyboard: %zu DOOM key events correct (E0 extended, F0 break, E1 pause skipped, "
                "PrtScr ignored, parity error flagged, timeout recovery, clock glitches filtered)\n", events.size());
    return 0;
}
