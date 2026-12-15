// tb_de1soc.cpp - Verilator integration test of rtl/board/de1soc/de1soc_top.sv
// through sim/board/tb_de1soc_top.sv. Two builds (rtl/board/board.mk):
//   sim-de1soc        sdram_ctrl_stub.sv (behavioural, no SDRAM pins)
//   sim-de1soc-sdram  real rtl/board/sdram_ctrl.sv + sim/board/sdram_model.h
//                     (-DREAL_SDRAM), a timing-checking IS42S16320 model
//
//  1. Emulates the Virtual JTAG TAP (DPI function vjtag_sim_step) and runs
//     the same protocol as scripts/de1soc/load.tcl: ID, hold CPU, write the
//     firmware at 0 and a test "WAD" (header + data) at 0x02000000 in large
//     DR scans, check the STATUS word count, read back samples, release.
//  2. Decodes the console UART on GPIO_0[0] (115200 8N1).
//  3. Sends a PS/2 Enter key when the firmware asks for one.
//  4. Captures a VGA frame (VGA_CLK / BLANK_N / HS / VS / RGB) and compares
//     every pixel with the firmware's test pattern.
//
// Usage: Vtb_de1soc_top +firmware=build/board/de1soc/de1soc_hello.bin
#include "Vtb_de1soc_top.h"
#ifdef REAL_SDRAM
#include "sdram_model.h"
#endif
#include "verilated.h"

#include <cctype>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <fstream>
#include <string>
#include <vector>

namespace {

// --------------------------------------------------------------------------
// Virtual JTAG emulation. Each TCK cycle is two clk cycles (TCK = 25 MHz
// with CLOCK_50, faster than a USB-Blaster II, to stress the clock crossing).
// --------------------------------------------------------------------------
struct TckCycle {
    bool tdi = false, cdr = false, sdr = false, udr = false, sample = false;
};

std::deque<TckCycle> g_queue;
std::vector<bool> g_captured;
unsigned g_ir = 0;
int g_phase = 0;                // 0: emit low half, 1: emit high half
TckCycle g_cur;

std::uint32_t pack(const TckCycle &c, bool tck)
{
    return (tck ? 1u : 0u) | (c.tdi ? 2u : 0u) | ((g_ir & 15u) << 2) |
           (c.cdr ? 1u << 6 : 0u) | (c.sdr ? 1u << 7 : 0u) | (c.udr ? 1u << 8 : 0u);
}

} // namespace

extern "C" int vjtag_sim_step(unsigned char tdo)
{
    if (g_phase == 0) {
        if (g_queue.empty())
            return static_cast<int>(pack(TckCycle{}, false));
        g_cur = g_queue.front();
        g_queue.pop_front();
        g_phase = 1;
        return static_cast<int>(pack(g_cur, false));
    }
    // Rising edge of TCK: tdo is the value the design drives before it.
    if (g_cur.sample)
        g_captured.push_back(tdo != 0);
    g_phase = 0;
    return static_cast<int>(pack(g_cur, true));
}

namespace {

std::uint64_t g_cycle = 0;
#ifdef REAL_SDRAM
SdramModel *g_sdram = nullptr;
#endif
Vtb_de1soc_top *g_top = nullptr;

// UART decoder
constexpr int UART_DIV = 434;           // 50 MHz / 115200, rounded
std::string g_console;
int g_uart_cnt = -1;
int g_uart_bit = 0;
unsigned g_uart_byte = 0;

// PS/2 sender: queue of (ps2_clk, ps2_dat) levels, one entry per 1250 clk
// (half period 25 us -> 20 kHz PS/2 clock).
std::deque<std::pair<bool, bool>> g_ps2;
int g_ps2_cnt = 0;

// VGA capture
constexpr int SCR_W = 640, SCR_H = 480;
bool g_vga_clk_prev = false, g_blank_prev = false, g_vs_prev = true;
int g_x = 0, g_y = -1;
int g_frames_seen = 0;
bool g_capture = false;
bool g_capture_done = false;
int g_capture_lines = 0;
std::vector<std::uint32_t> g_screen(SCR_W * SCR_H, 0xFFFFFFFFu);

void ps2_send_byte(std::uint8_t b)
{
    std::vector<bool> bits;
    bits.push_back(false);                          // start
    int ones = 0;
    for (int i = 0; i < 8; i++) {
        bool v = (b >> i) & 1;
        ones += v;
        bits.push_back(v);
    }
    bits.push_back((ones & 1) == 0);                // odd parity
    bits.push_back(true);                           // stop
    for (bool v : bits) {
        g_ps2.push_back({true, v});
        g_ps2.push_back({false, v});                // device -> host: sampled on falling clk
    }
    for (int i = 0; i < 4; i++)
        g_ps2.push_back({true, true});
}

void tick()
{
    Vtb_de1soc_top &t = *g_top;

    // PS/2 lines
    if (++g_ps2_cnt >= 1250) {
        g_ps2_cnt = 0;
        if (!g_ps2.empty()) {
            t.PS2_CLK = g_ps2.front().first;
            t.PS2_DAT = g_ps2.front().second;
            g_ps2.pop_front();
        } else {
            t.PS2_CLK = 1;
            t.PS2_DAT = 1;
        }
    }

    t.CLOCK_50 = 0;
    t.eval();
#ifdef REAL_SDRAM
    // Falling edge of CLOCK_50 = rising edge of DRAM_CLK.
    SdramPins p{t.DRAM_CS_N, t.DRAM_RAS_N, t.DRAM_CAS_N, t.DRAM_WE_N, t.DRAM_CKE,
                t.DRAM_BA, t.DRAM_ADDR, static_cast<std::uint8_t>((t.DRAM_UDQM << 1) | t.DRAM_LDQM),
                t.DRAM_DQ_OE, t.DRAM_DQ};
    // The model starts once sdram_ctrl has seen its reset (the first clock
    // edges show Verilator's random power-up state, not FPGA behaviour).
    if (g_cycle >= 4) {
        SdramModel::Drive d = g_sdram->edge(p);
        t.dq_model_en = d.en;
        t.dq_model = d.data;
        t.eval();
    }
#endif
    t.CLOCK_50 = 1;
    t.eval();
    g_cycle++;

    // UART RX on GPIO_0[0]
    bool tx = (t.GPIO_0 & 1u) != 0;
    if (g_uart_cnt < 0) {
        if (!tx) {
            g_uart_cnt = UART_DIV + UART_DIV / 2;   // middle of data bit 0
            g_uart_bit = 0;
            g_uart_byte = 0;
        }
    } else if (--g_uart_cnt == 0) {
        if (g_uart_bit < 8) {
            g_uart_byte |= (tx ? 1u : 0u) << g_uart_bit;
            g_uart_bit++;
            g_uart_cnt = UART_DIV;
        } else {
            if (!tx)
                std::printf("WARN: UART framing error\n");
            char c = static_cast<char>(g_uart_byte);
            g_console += c;
            std::putchar(c);
            std::fflush(stdout);
            g_uart_cnt = -1;
        }
    }

    // VGA: sample on rising VGA_CLK.
    bool vclk = t.VGA_CLK != 0;
    if (vclk && !g_vga_clk_prev) {
        bool blank_n = t.VGA_BLANK_N != 0;
        bool vs = t.VGA_VS != 0;
        if (!vs && g_vs_prev) {                     // vsync start (active low)
            g_frames_seen++;
            if (g_capture && !g_capture_done && g_y >= SCR_H - 1)
                g_capture_done = true;
            g_y = -1;
        }
        if (blank_n && !g_blank_prev) {
            g_y++;
            g_x = 0;
        }
        if (blank_n && g_capture && !g_capture_done && g_y >= 0 && g_y < SCR_H && g_x < SCR_W) {
            g_screen[g_y * SCR_W + g_x] =
                (std::uint32_t(t.VGA_R) << 16) | (std::uint32_t(t.VGA_G) << 8) | t.VGA_B;
        }
        if (blank_n)
            g_x++;
        g_blank_prev = blank_n;
        g_vs_prev = vs;
    }
    g_vga_clk_prev = vclk;
}

void run_jtag()
{
    while (!g_queue.empty() || g_phase != 0)
        tick();
    for (int i = 0; i < 20; i++)
        tick();
}

void ir_shift(unsigned ir)
{
    for (int i = 0; i < 6; i++)
        g_queue.push_back(TckCycle{});
    run_jtag();
    g_ir = ir;
    for (int i = 0; i < 6; i++)
        g_queue.push_back(TckCycle{});
    run_jtag();
}

// Shift `bits` (LSB first) and return the captured bits.
std::vector<bool> dr_shift(const std::vector<bool> &bits)
{
    g_captured.clear();
    TckCycle c;
    c.cdr = true;
    g_queue.push_back(c);
    for (bool b : bits) {
        TckCycle s;
        s.sdr = true;
        s.tdi = b;
        s.sample = true;
        g_queue.push_back(s);
    }
    g_queue.push_back(TckCycle{});                  // Exit1-DR
    TckCycle u;
    u.udr = true;
    g_queue.push_back(u);
    run_jtag();
    return g_captured;
}

std::vector<bool> word_bits(std::uint32_t w)
{
    std::vector<bool> v;
    for (int i = 0; i < 32; i++)
        v.push_back((w >> i) & 1);
    return v;
}

std::uint32_t bits_word(const std::vector<bool> &v)
{
    std::uint32_t w = 0;
    for (int i = 0; i < 32 && i < static_cast<int>(v.size()); i++)
        w |= std::uint32_t(v[i]) << i;
    return w;
}

std::uint32_t dr32(unsigned ir, std::uint32_t value)
{
    ir_shift(ir);
    return bits_word(dr_shift(word_bits(value)));
}

enum : unsigned { IR_ID = 1, IR_ADDR = 2, IR_WRITE = 3, IR_READ = 4, IR_CTRL = 5, IR_STATUS = 6 };

void write_stream(std::uint32_t addr, const std::vector<std::uint8_t> &bytes, std::size_t chunk_bytes)
{
    dr32(IR_ADDR, addr);
    ir_shift(IR_WRITE);
    for (std::size_t off = 0; off < bytes.size(); off += chunk_bytes) {
        std::size_t n = std::min(chunk_bytes, bytes.size() - off);
        std::vector<bool> bits;
        for (std::size_t i = 0; i < n; i++)
            for (int b = 0; b < 8; b++)
                bits.push_back((bytes[off + i] >> b) & 1);
        dr_shift(bits);
    }
}

std::uint32_t read_word(std::uint32_t addr)
{
    dr32(IR_ADDR, addr);
    dr32(IR_READ, 0);                   // starts the read
    return dr32(IR_READ, 0);            // returns it (and reads addr + 4)
}

int g_failures = 0;

// Replay a scan log written by sim/board/quartus_stp_mock.tcl (load.tcl).
// Returns the number of captured 32-bit values that differ from the model.
int replay(const std::string &path, int &scans)
{
    std::ifstream in(path);
    std::string kind;
    int mismatches = 0;
    scans = 0;
    while (in >> kind) {
        if (kind == "IR") {
            unsigned v;
            in >> v;
            ir_shift(v);
        } else if (kind == "DR") {
            std::size_t len;
            std::string hex, cap;
            in >> len >> hex >> cap;
            std::vector<bool> bits(len);
            for (std::size_t i = 0; i < len; i++) {
                char c = hex[hex.size() - 1 - i / 4];
                unsigned d = std::isdigit(static_cast<unsigned char>(c)) ? unsigned(c - '0')
                                                                          : unsigned(std::toupper(c) - 'A' + 10);
                bits[i] = (d >> (i % 4)) & 1;
            }
            std::vector<bool> got = dr_shift(bits);
            if (cap != "-") {
                std::uint32_t exp = static_cast<std::uint32_t>(std::stoul(cap, nullptr, 16));
                std::uint32_t w = bits_word(got);
                if (w != exp) {
                    if (mismatches < 5)
                        std::printf("replay scan %d: RTL returned 0x%08X, model 0x%08X\n", scans, w, exp);
                    mismatches++;
                }
            }
        }
        scans++;
    }
    return mismatches;
}

void check(bool ok, const char *what)
{
    std::printf("%s: %s\n", ok ? "PASS" : "FAIL", what);
    if (!ok)
        g_failures++;
}

bool run_until(const std::string &text, std::uint64_t max_cycles)
{
    std::uint64_t end = g_cycle + max_cycles;
    while (g_cycle < end) {
        tick();
        if (g_console.find(text) != std::string::npos)
            return true;
    }
    return false;
}

std::uint32_t pattern(std::uint32_t x, std::uint32_t y)
{
    return (((x * 13u) & 255u) << 16) | (((y * 19u) & 255u) << 8) | ((x ^ y) & 255u);
}

} // namespace

int main(int argc, char **argv)
{
    Verilated::commandArgs(argc, argv);
    std::string fw_path = "build/board/de1soc/de1soc_hello.bin";
    if (const char *arg = Verilated::commandArgsPlusMatch("firmware="))
        if (*arg)
            fw_path = std::string(arg).substr(std::string("+firmware=").size());

    std::string replay_path, wad_path, write_wad;
    if (const char *arg = Verilated::commandArgsPlusMatch("replay="))
        if (*arg)
            replay_path = std::string(arg).substr(8);
    if (const char *arg = Verilated::commandArgsPlusMatch("wad="))
        if (*arg)
            wad_path = std::string(arg).substr(5);
    if (const char *arg = Verilated::commandArgsPlusMatch("write-wad="))
        if (*arg)
            write_wad = std::string(arg).substr(11);

    std::ifstream f(fw_path, std::ios::binary);
    if (!f) {
        std::printf("FAIL: cannot open %s\n", fw_path.c_str());
        return 1;
    }
    std::vector<std::uint8_t> fw((std::istreambuf_iterator<char>(f)), {});
    while (fw.size() % 4)
        fw.push_back(0);

    // Test "WAD": 5001 bytes of pseudo-random data.
    std::vector<std::uint8_t> wad(5001);
    std::uint32_t seed = 12345;
    for (auto &b : wad) {
        seed = seed * 1103515245u + 12345u;
        b = static_cast<std::uint8_t>(seed >> 16);
    }
    if (!write_wad.empty()) {
        std::ofstream o(write_wad, std::ios::binary);
        o.write(reinterpret_cast<const char *>(wad.data()), static_cast<std::streamsize>(wad.size()));
        std::printf("wrote test WAD %s (%zu bytes)\n", write_wad.c_str(), wad.size());
        return 0;
    }
    if (!wad_path.empty()) {
        std::ifstream w(wad_path, std::ios::binary);
        wad.assign(std::istreambuf_iterator<char>(w), {});
    }
    std::uint32_t wad_sum = 0;
    for (auto b : wad)
        wad_sum = wad_sum * 31u + b;
    std::vector<std::uint8_t> wad_img = {0x57, 0x41, 0x44, 0x30};    // "WAD0"
    for (int i = 0; i < 4; i++)
        wad_img.push_back(static_cast<std::uint8_t>(wad.size() >> (8 * i)));
    wad_img.resize(16, 0);
    wad_img.insert(wad_img.end(), wad.begin(), wad.end());
    while (wad_img.size() % 4)
        wad_img.push_back(0);

    g_top = new Vtb_de1soc_top;
#ifdef REAL_SDRAM
    g_sdram = new SdramModel(20.0, 777);
#endif
    Vtb_de1soc_top &t = *g_top;
    t.KEY = 0xF;
    t.SW = 0;
    t.PS2_CLK = 1;
    t.PS2_DAT = 1;
    t.CLOCK_50 = 0;

    // Power-on reset (2^16 cycles) plus SDRAM init (200 us with the real
    // controller).
    for (int i = 0; i < 70000 || ((t.LEDR & 1) == 0 && i < 200000); i++)
        tick();
    check((t.LEDR & 0x3) == 0x3, "after reset: SDRAM init done, CPU held (LEDR[1:0])");

    if (!replay_path.empty()) {
        int scans = 0;
        int bad = replay(replay_path, scans);
        std::printf("replayed %d scans from %s\n", scans, replay_path.c_str());
        check(scans > 20 && bad == 0, "load.tcl scan log replayed through RTL, all captured values match");
        for (int i = 0; i < 20; i++)
            tick();
        check((t.LEDR & 0x6) == 0x4, "CPU running after load.tcl released it (LEDR[2:1])");
    } else {
        // --- the load.tcl sequence ---
        check(dr32(IR_ID, 0) == 0x4A4C4431u, "JTAG ID register = JLD1");
        dr32(IR_CTRL, 3);                                   // hold + clear
        std::uint32_t st = dr32(IR_STATUS, 0);
        check((st & 0x03) == 0x03 && (st >> 8) == 0, "STATUS: init_done, grant, count cleared");

        write_stream(0x00000000u, fw, 1024);
        write_stream(0x02000000u, wad_img, 4096);
        for (int i = 0; i < 200; i++)
            tick();
        st = dr32(IR_STATUS, 0);
        std::uint32_t expect_words = static_cast<std::uint32_t>((fw.size() + wad_img.size()) / 4);
        std::printf("STATUS 0x%08X, words %u (expected %u)\n", st, st >> 8, expect_words);
        check((st >> 8) == expect_words && (st & 0x0C) == 0, "loader word count, no overflow/error");

        bool ok = true;
        for (std::size_t i : {std::size_t(0), fw.size() / 2 & ~std::size_t(3), fw.size() - 4}) {
            std::uint32_t exp = fw[i] | fw[i + 1] << 8 | fw[i + 2] << 16 | std::uint32_t(fw[i + 3]) << 24;
            std::uint32_t got = read_word(static_cast<std::uint32_t>(i));
            if (got != exp) {
                std::printf("verify fw @0x%zx: got 0x%08X exp 0x%08X\n", i, got, exp);
                ok = false;
            }
        }
        ok = ok && read_word(0x02000000u) == 0x30444157u && read_word(0x02000004u) == wad.size();
        check(ok, "JTAG read-back of firmware and WAD header");

        dr32(IR_CTRL, 0);                                   // release the CPU
        for (int i = 0; i < 20; i++)
            tick();
        check((t.LEDR & 0x6) == 0x4, "CPU running, loader released bus (LEDR[2:1])");
    }

    // --- firmware ---
    check(run_until("SDRAM OK\n", 20'000'000), "console: Hello / Timer OK / SDRAM OK");
    {
        std::size_t dots = 0, nl = 0;
        std::size_t a = g_console.find("Timer OK\n"), b = g_console.find("SDRAM OK");
        for (std::size_t i = a + 9; a != std::string::npos && i < b; i++) {
            dots += g_console[i] == '.';
            nl += g_console[i] == '\n';
        }
        std::printf("console burst: %zu dots, %zu newlines\n", dots, nl);
        check(dots == 395 && nl == 6, "400-byte console burst (> UART FIFO) arrives complete (CPU stalls)");
    }
    check(run_until("Frame OK\n", 40'000'000), "console: WAD header + Frame OK");
    char expect[80];
    std::snprintf(expect, sizeof expect, "WAD size 0x%08X sum 0x%08X", unsigned(wad.size()), wad_sum);
    check(g_console.find(expect) != std::string::npos, "firmware reads WAD written over JTAG (size + checksum)");

    check(run_until("Press a key\n", 5'000'000), "console: Press a key");
    ps2_send_byte(0x5A);                                // Enter make code
    check(run_until("Done\n", 20'000'000), "console: Key + Done");
    check(g_console.find("Key 0x8000010D") != std::string::npos,
          "PS/2 Enter -> key FIFO event 0x8000010D (pressed, KEY_ENTER)");
    for (int i = 0; i < 100; i++)
        tick();
    check((t.LEDR & 0x78) == 0x08, "LEDR: exited with code 0, no trap, no bus fault");
    check(t.HEX0 == 0x40 && t.HEX1 == 0x40, "HEX shows exit code 00");

    // --- VGA ---
    int start_frames = g_frames_seen;
    while (g_frames_seen < start_frames + 1)
        tick();
    g_capture = true;
    std::uint64_t limit = g_cycle + 3'000'000;
    while (!g_capture_done && g_cycle < limit)
        tick();
    check(g_capture_done, "captured one VGA frame");

    int bad = 0;
    for (int y = 0; y < SCR_H; y++) {
        for (int x = 0; x < SCR_W; x++) {
            std::uint32_t exp = 0;
            if (y >= 40 && y < 440)
                exp = pattern(static_cast<std::uint32_t>(x / 2), static_cast<std::uint32_t>((y - 40) / 2));
            std::uint32_t got = g_screen[y * SCR_W + x];
            if (got != exp) {
                if (bad < 5)
                    std::printf("pixel (%d,%d): got 0x%06X exp 0x%06X\n", x, y, got, exp);
                bad++;
            }
        }
    }
    check(bad == 0, "VGA 640x480: 320x200 pattern scaled 2x, letterboxed, RGB888 exact");
    check(t.VGA_SYNC_N == 0, "VGA_SYNC_N = 0");

#ifdef REAL_SDRAM
    g_sdram->finish(static_cast<double>(g_cycle) * 20.0);
    std::printf("SDRAM model: CL%d BL%d, %d timing/protocol errors\n", g_sdram->cl, g_sdram->bl, g_sdram->errors);
    check(g_sdram->errors == 0, "real sdram_ctrl: no SDRAM timing or protocol violations");
#endif
    std::printf("%s: tb_de1soc (%d failures, %llu cycles)\n", g_failures ? "FAIL" : "PASS",
                g_failures, static_cast<unsigned long long>(g_cycle));
    delete g_top;
    return g_failures ? 1 : 0;
}
