// tb_de1soc_doom.cpp - DOOM on the DE1-SoC top level in Verilator.
//
// Runs build/doom-board/doom.bin on rtl/board/de1soc/de1soc_top.sv (via
// sim/board/tb_de1soc_top.sv) with the real rtl/board/sdram_ctrl.sv and the
// timing-checking SDRAM model (sim/board/sdram_model.h): the same RTL that
// goes into Quartus, including doom_core's cache and the JTAG loader.
//
//  1. Power-on reset and SDRAM initialisation.
//  2. Loader path: the emulated Virtual JTAG holds the CPU and writes the
//     first +jtag-bytes of the firmware through jtag_loader (as load.tcl
//     does). The rest of the firmware and the WAD image are preloaded into
//     the SDRAM model directly (a 29 MB JTAG load would take hours of
//     simulation). Words from both parts are read back over JTAG, which
//     also checks the preload address mapping, then the CPU is released.
//  3. Console from the UART pin (GPIO_0[0]) is printed.
//  4. Keys from a script (same format as sim/keys/*.txt: "FRAME down|up
//     DOOMKEY") are sent as PS/2 scancodes on PS2_CLK/PS2_DAT once the
//     presented-frame count reaches FRAME.
//  5. After selected frames, the next complete VGA frame is captured from
//     VGA_R/G/B, VGA_BLANK_N, VGA_HS/VS sampled on VGA_CLK (what a monitor
//     shows) and written as a 640x480 PPM. With +ref-dir, the 320x200
//     picture inside the letterbox is compared with the doom_soc frame of
//     the same number (frame_NNNNN.ppm from make sim-doom-board).
//  6. Checks: no trap, no bus fault, no SDRAM timing/protocol errors, and a
//     shadow memory: every CPU access to SDRAM is replayed on an ideal
//     memory and every read must return what the ideal memory holds (cache
//     coherence, controller and byte-lane check).
//
// Plusargs:
//   +firmware=PATH  +wad-image=PATH  +keys=PATH  +out=DIR
//   +frames=N        stop after N presented frames (default 30)
//   +save-every=K    capture VGA after every K-th frame (default 5)
//   +save=a,b,c      also capture after these frames
//   +ingame-from=F   frames >= F count as in-game for the fps estimate
//   +ref-dir=DIR     compare captures with DIR/frame_NNNNN.ppm (320x200)
//   +jtag-bytes=N    bytes of the firmware loaded over JTAG (default 4096)
//   +max-cycles=N    give up after N cycles (default 3e9)
#include "Vtb_de1soc_top.h"
#include "sdram_model.h"
#include "verilated.h"

#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <fstream>
#include <set>
#include <sstream>
#include <string>
#include <vector>

namespace {

// --------------------------------------------------------------------------
// Virtual JTAG emulation (same protocol as tb_de1soc.cpp): each TCK cycle
// is two clk cycles.
// --------------------------------------------------------------------------
struct TckCycle {
    bool tdi = false, cdr = false, sdr = false, udr = false, sample = false;
};

std::deque<TckCycle> g_queue;
std::vector<bool> g_captured;
unsigned g_ir = 0;
int g_phase = 0;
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
    if (g_cur.sample)
        g_captured.push_back(tdo != 0);
    g_phase = 0;
    return static_cast<int>(pack(g_cur, true));
}

namespace {

constexpr double CLK_HZ = 50e6;
constexpr std::uint32_t EXT_BYTES = 0x04000000u;
constexpr std::uint32_t WAD_BASE = 0x02000000u;

std::uint64_t g_cycle = 0;
SdramModel *g_sdram = nullptr;
Vtb_de1soc_top *g_top = nullptr;
int g_failures = 0;

void check(bool ok, const char *what)
{
    std::printf("%s: %s\n", ok ? "PASS" : "FAIL", what);
    if (!ok)
        g_failures++;
}

// ---- UART decoder ----------------------------------------------------------
constexpr int UART_DIV = 434;
std::string g_console;
int g_uart_cnt = -1, g_uart_bit = 0;
unsigned g_uart_byte = 0;

// ---- PS/2 sender: (clk, dat) levels, one entry per 1250 clk -----------------
std::deque<std::pair<bool, bool>> g_ps2;
int g_ps2_cnt = 0;

void ps2_send_byte(std::uint8_t b)
{
    std::vector<bool> bits;
    bits.push_back(false);
    int ones = 0;
    for (int i = 0; i < 8; i++) {
        bool v = (b >> i) & 1;
        ones += v;
        bits.push_back(v);
    }
    bits.push_back((ones & 1) == 0);
    bits.push_back(true);
    for (bool v : bits) {
        g_ps2.push_back({true, v});
        g_ps2.push_back({false, v});
    }
    for (int i = 0; i < 4; i++)
        g_ps2.push_back({true, true});
}

// DOOM key code (doomkeys.h) -> PS/2 set 2 make code, 0xE0xx = extended.
int ps2_code(unsigned doomkey)
{
    switch (doomkey) {
    case 13: return 0x5A;       // Enter
    case 27: return 0x76;       // Escape
    case 0xAD: return 0xE075;   // up
    case 0xAF: return 0xE072;   // down
    case 0xAC: return 0xE06B;   // left
    case 0xAE: return 0xE074;   // right
    case 0xA3: return 0x14;     // fire = left Ctrl
    case 0xA2: return 0x29;     // use = space
    case 'y': return 0x35;
    case 'n': return 0x31;
    default: return -1;
    }
}

void ps2_key(unsigned doomkey, bool pressed)
{
    int code = ps2_code(doomkey);
    if (code < 0) {
        std::printf("WARN: no PS/2 scancode for DOOM key %u\n", doomkey);
        return;
    }
    if (code > 0xFF)
        ps2_send_byte(0xE0);
    if (!pressed)
        ps2_send_byte(0xF0);
    ps2_send_byte(static_cast<std::uint8_t>(code & 0xFF));
}

// ---- VGA capture -------------------------------------------------------------
constexpr int SCR_W = 640, SCR_H = 480;
bool g_vga_clk_prev = false, g_blank_prev = false, g_vs_prev = true;
int g_x = 0, g_y = -1;
int g_cap_state = 0;            // 0 idle, 1 armed (wait vsync), 2 capturing, 3 done
std::vector<std::uint32_t> g_screen(SCR_W * SCR_H, 0);

// ---- Shadow memory (ideal SDRAM) for the coherence check -------------------
std::vector<std::uint32_t> g_shadow(EXT_BYTES / 4, 0);
std::vector<std::uint8_t> g_known(EXT_BYTES / 4, 0);   // byte-lane mask
std::uint64_t g_ext_reads = 0, g_ext_fetches = 0, g_ext_writes = 0, g_io_accesses = 0;
std::uint64_t g_shadow_errors = 0;
std::uint32_t g_last_pc = 0;

void shadow_access(std::uint32_t addr, std::uint32_t wstrb, std::uint32_t wdata,
                   std::uint32_t rdata, bool instr)
{
    std::uint32_t i = addr >> 2;
    if (wstrb) {
        g_ext_writes++;
        std::uint32_t m = 0;
        for (int l = 0; l < 4; l++)
            if (wstrb & (1u << l))
                m |= 0xFFu << (8 * l);
        g_shadow[i] = (g_shadow[i] & ~m) | (wdata & m);
        g_known[i] |= static_cast<std::uint8_t>(wstrb);
        return;
    }
    if (instr)
        g_ext_fetches++;
    else
        g_ext_reads++;
    std::uint32_t m = 0;
    for (int l = 0; l < 4; l++)
        if (g_known[i] & (1u << l))
            m |= 0xFFu << (8 * l);
    if ((rdata & m) != (g_shadow[i] & m)) {
        if (g_shadow_errors < 10)
            std::printf("SHADOW MISMATCH @cycle %llu: %s 0x%08X returned 0x%08X, expected 0x%08X (mask 0x%08X)\n",
                        static_cast<unsigned long long>(g_cycle), instr ? "fetch" : "load", addr,
                        rdata, g_shadow[i], m);
        g_shadow_errors++;
    }
    // Bytes never written (uninitialised memory) are learnt from the read.
    g_shadow[i] = (g_shadow[i] & m) | (rdata & ~m);
    g_known[i] = 0xF;
}

// sdram_ctrl address mapping: bank = A[12:11], row = A[25:13],
// column = {A[10:2], 0}; low half-word at the even column.
void preload_word(std::uint32_t addr, std::uint32_t w)
{
    int b = (addr >> 11) & 3, r = (addr >> 13) & 0x1FFF, c = ((addr >> 2) & 0x1FF) << 1;
    g_sdram->poke(b, r, c, static_cast<std::uint16_t>(w));
    g_sdram->poke(b, r, c + 1, static_cast<std::uint16_t>(w >> 16));
    g_shadow[addr >> 2] = w;
    g_known[addr >> 2] = 0xF;
}

std::uint64_t g_frames = 0;
bool g_frame_pulse = false;
unsigned g_model_en_prev = 0, g_model_dq_prev = 0;

void tick()
{
    Vtb_de1soc_top &t = *g_top;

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
    // Falling edge of CLOCK_50 = rising edge of DRAM_CLK.
    SdramPins p{t.DRAM_CS_N, t.DRAM_RAS_N, t.DRAM_CAS_N, t.DRAM_WE_N, t.DRAM_CKE,
                t.DRAM_BA, t.DRAM_ADDR, static_cast<std::uint8_t>((t.DRAM_UDQM << 1) | t.DRAM_LDQM),
                t.DRAM_DQ_OE, t.DRAM_DQ};
    if (g_cycle >= 4) {
        SdramModel::Drive d = g_sdram->edge(p);
        unsigned en = d.en ? 1u : 0u, dq = d.en ? d.data : 0u;
        if (en != g_model_en_prev || dq != g_model_dq_prev) {
            t.dq_model_en = en;
            t.dq_model = static_cast<std::uint16_t>(dq);
            t.eval();
            g_model_en_prev = en;
            g_model_dq_prev = dq;
        }
    }

    // CPU bus as sampled by the coming clock edge.
    if (t.DBG_MEM_VALID && t.DBG_MEM_READY) {
        std::uint32_t a = t.DBG_MEM_ADDR;
        if (t.DBG_MEM_INSTR)
            g_last_pc = a;
        if (a < EXT_BYTES)
            shadow_access(a, t.DBG_MEM_WSTRB, t.DBG_MEM_WDATA, t.DBG_MEM_RDATA, t.DBG_MEM_INSTR);
        else
            g_io_accesses++;
    }
    g_frame_pulse = t.DBG_FRAME_VALID;

    t.CLOCK_50 = 1;
    t.eval();
    g_cycle++;
    if (g_frame_pulse)
        g_frames++;

    // UART RX on GPIO_0[0]
    bool tx = (t.GPIO_0 & 1u) != 0;
    if (g_uart_cnt < 0) {
        if (!tx) {
            g_uart_cnt = UART_DIV + UART_DIV / 2;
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
        if (!vs && g_vs_prev) {                     // vsync start
            if (g_cap_state == 2 && g_y >= SCR_H - 1)
                g_cap_state = 3;
            else if (g_cap_state == 1)
                g_cap_state = 2;
            g_y = -1;
        }
        if (blank_n && !g_blank_prev) {
            g_y++;
            g_x = 0;
        }
        if (blank_n && g_cap_state == 2 && g_y >= 0 && g_y < SCR_H && g_x < SCR_W)
            g_screen[g_y * SCR_W + g_x] =
                (std::uint32_t(t.VGA_R) << 16) | (std::uint32_t(t.VGA_G) << 8) | t.VGA_B;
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
    g_queue.push_back(TckCycle{});
    TckCycle u;
    u.udr = true;
    g_queue.push_back(u);
    run_jtag();
    return g_captured;
}

std::uint32_t dr32(unsigned ir, std::uint32_t value)
{
    ir_shift(ir);
    std::vector<bool> v;
    for (int i = 0; i < 32; i++)
        v.push_back((value >> i) & 1);
    std::vector<bool> got = dr_shift(v);
    std::uint32_t w = 0;
    for (int i = 0; i < 32 && i < static_cast<int>(got.size()); i++)
        w |= std::uint32_t(got[i]) << i;
    return w;
}

enum : unsigned { IR_ID = 1, IR_ADDR = 2, IR_WRITE = 3, IR_READ = 4, IR_CTRL = 5, IR_STATUS = 6 };

void jtag_write(std::uint32_t addr, const std::uint8_t *bytes, std::size_t n, std::size_t chunk)
{
    dr32(IR_ADDR, addr);
    ir_shift(IR_WRITE);
    for (std::size_t off = 0; off < n; off += chunk) {
        std::size_t len = std::min(chunk, n - off);
        std::vector<bool> bits;
        for (std::size_t i = 0; i < len; i++)
            for (int b = 0; b < 8; b++)
                bits.push_back((bytes[off + i] >> b) & 1);
        dr_shift(bits);
    }
}

std::uint32_t jtag_read(std::uint32_t addr)
{
    dr32(IR_ADDR, addr);
    dr32(IR_READ, 0);
    return dr32(IR_READ, 0);
}

std::vector<std::uint8_t> read_file(const std::string &path)
{
    std::ifstream f(path, std::ios::binary);
    if (!f) {
        std::printf("FAIL: cannot open %s\n", path.c_str());
        std::exit(1);
    }
    std::vector<std::uint8_t> v((std::istreambuf_iterator<char>(f)), {});
    while (v.size() % 4)
        v.push_back(0);
    return v;
}

std::uint32_t word_at(const std::vector<std::uint8_t> &v, std::size_t i)
{
    return v[i] | v[i + 1] << 8 | v[i + 2] << 16 | std::uint32_t(v[i + 3]) << 24;
}

std::string plusarg(const char *name, const std::string &def)
{
    std::string key = std::string(name) + "=";
    if (const char *arg = Verilated::commandArgsPlusMatch(key.c_str()))
        if (*arg)
            return std::string(arg).substr(key.size() + 1);
    return def;
}

struct KeyEvent {
    std::uint64_t frame;
    bool pressed;
    unsigned key;
};

std::vector<KeyEvent> read_keys(const std::string &path)
{
    std::vector<KeyEvent> keys;
    std::ifstream in(path);
    if (!in) {
        std::printf("FAIL: cannot open key script %s\n", path.c_str());
        std::exit(1);
    }
    std::string line;
    while (std::getline(in, line)) {
        if (line.empty() || line[0] == '#')
            continue;
        std::istringstream f(line);
        KeyEvent e{};
        std::string action, key;
        if (!(f >> e.frame >> action >> key))
            continue;
        e.pressed = action == "down";
        e.key = static_cast<unsigned>(std::stoul(key, nullptr, 0));
        keys.push_back(e);
    }
    return keys;
}

void save_ppm(const std::string &path)
{
    std::ofstream o(path, std::ios::binary);
    o << "P6\n" << SCR_W << ' ' << SCR_H << "\n255\n";
    for (std::uint32_t px : g_screen) {
        o.put(static_cast<char>(px >> 16));
        o.put(static_cast<char>(px >> 8));
        o.put(static_cast<char>(px));
    }
}

// Compare the 320x200 picture in the letterbox (2x scaled, rows 40..439)
// with a doom_soc framebuffer dump. Returns differing pixels, -1 if no ref.
long compare_ref(const std::string &path)
{
    std::ifstream in(path, std::ios::binary);
    if (!in)
        return -1;
    std::string magic;
    int w, h, maxv;
    in >> magic >> w >> h >> maxv;
    in.get();
    if (magic != "P6" || w != 320 || h != 200)
        return -1;
    std::vector<std::uint8_t> ref(static_cast<std::size_t>(w) * h * 3);
    in.read(reinterpret_cast<char *>(ref.data()), static_cast<std::streamsize>(ref.size()));
    long bad = 0;
    for (int y = 0; y < SCR_H; y++)
        for (int x = 0; x < SCR_W; x++) {
            std::uint32_t exp = 0;
            if (y >= 40 && y < 440) {
                std::size_t i = (static_cast<std::size_t>((y - 40) / 2) * 320 + x / 2) * 3;
                exp = std::uint32_t(ref[i]) << 16 | std::uint32_t(ref[i + 1]) << 8 | ref[i + 2];
            }
            bad += g_screen[y * SCR_W + x] != exp;
        }
    return bad;
}

} // namespace

int main(int argc, char **argv)
{
    Verilated::commandArgs(argc, argv);
    std::string fw_path = plusarg("firmware", "build/doom-board/doom.bin");
    std::string wad_path = plusarg("wad-image", "build/doom-board/wad.img");
    std::string keys_path = plusarg("keys", "");
    std::string out_dir = plusarg("out", "build/board/de1soc/doom");
    std::string ref_dir = plusarg("ref-dir", "");
    std::uint64_t target_frames = std::stoull(plusarg("frames", "30"));
    std::uint64_t save_every = std::stoull(plusarg("save-every", "5"));
    std::uint64_t ingame_from = std::stoull(plusarg("ingame-from", "0"));
    std::uint64_t max_cycles = std::stoull(plusarg("max-cycles", "3000000000"));
    std::size_t jtag_bytes = std::stoull(plusarg("jtag-bytes", "4096"));
    std::set<std::uint64_t> save_set;
    {
        std::stringstream ss(plusarg("save", ""));
        std::string item;
        while (std::getline(ss, item, ','))
            if (!item.empty())
                save_set.insert(std::stoull(item));
    }

    std::vector<std::uint8_t> fw = read_file(fw_path);
    std::vector<std::uint8_t> wad = read_file(wad_path);
    std::vector<KeyEvent> keys;
    if (!keys_path.empty())
        keys = read_keys(keys_path);
    jtag_bytes = std::min(jtag_bytes & ~std::size_t(3), fw.size());
    std::printf("[tb] firmware %s (%zu bytes, %zu over JTAG), WAD image %s (%zu bytes), %zu key events\n",
                fw_path.c_str(), fw.size(), jtag_bytes, wad_path.c_str(), wad.size(), keys.size());
    if (fw.size() > WAD_BASE || WAD_BASE + wad.size() > EXT_BYTES) {
        std::printf("FAIL: firmware or WAD image does not fit\n");
        return 1;
    }

    g_top = new Vtb_de1soc_top;
    g_sdram = new SdramModel(20.0, 777);
    Vtb_de1soc_top &t = *g_top;
    t.KEY = 0xF;
    t.SW = 0;
    t.PS2_CLK = 1;
    t.PS2_DAT = 1;
    t.CLOCK_50 = 0;

    auto wall_start = std::chrono::steady_clock::now();
    for (int i = 0; i < 70000 || ((t.LEDR & 1) == 0 && i < 200000); i++)
        tick();
    check((t.LEDR & 0x3) == 0x3, "after reset: SDRAM init done, CPU held (LEDR[1:0])");

    // ---- load ----
    check(dr32(IR_ID, 0) == 0x4A4C4431u, "JTAG ID register = JLD1");
    dr32(IR_CTRL, 3);                                       // hold + clear
    jtag_write(0, fw.data(), jtag_bytes, 1024);
    for (int i = 0; i < 200; i++)
        tick();
    std::uint32_t st = dr32(IR_STATUS, 0);
    check((st >> 8) == jtag_bytes / 4 && (st & 0x0C) == 0, "JTAG loader: word count, no overflow/error");

    for (std::size_t i = jtag_bytes; i < fw.size(); i += 4)
        preload_word(static_cast<std::uint32_t>(i), word_at(fw, i));
    for (std::size_t i = 0; i < wad.size(); i += 4)
        preload_word(WAD_BASE + static_cast<std::uint32_t>(i), word_at(wad, i));
    // The JTAG-written part goes into the shadow too.
    for (std::size_t i = 0; i < jtag_bytes; i += 4) {
        g_shadow[i >> 2] = word_at(fw, i);
        g_known[i >> 2] = 0xF;
    }

    bool ok = true;
    std::vector<std::uint32_t> probes = {0, static_cast<std::uint32_t>(jtag_bytes - 4),
                                         static_cast<std::uint32_t>(jtag_bytes),
                                         static_cast<std::uint32_t>(fw.size() / 2 & ~std::size_t(3)),
                                         static_cast<std::uint32_t>(fw.size() - 4)};
    for (std::uint32_t a : probes) {
        std::uint32_t got = jtag_read(a), exp = word_at(fw, a);
        if (got != exp) {
            std::printf("read-back fw @0x%08X: 0x%08X, expected 0x%08X\n", a, got, exp);
            ok = false;
        }
    }
    for (std::uint32_t off : {0u, 4u, 16u, static_cast<std::uint32_t>(wad.size() / 2 & ~std::size_t(3)),
                              static_cast<std::uint32_t>(wad.size() - 4)}) {
        std::uint32_t got = jtag_read(WAD_BASE + off), exp = word_at(wad, off);
        if (got != exp) {
            std::printf("read-back WAD @0x%08X: 0x%08X, expected 0x%08X\n", WAD_BASE + off, got, exp);
            ok = false;
        }
    }
    check(ok, "JTAG read-back of JTAG-written and preloaded firmware/WAD words");

    dr32(IR_CTRL, 0);                                       // release the CPU
    for (int i = 0; i < 20; i++)
        tick();
    check((t.LEDR & 0x6) == 0x4, "CPU running, loader released bus (LEDR[2:1])");
    std::uint64_t cpu_start = g_cycle;
    std::printf("[tb] CPU released at cycle %llu\n", static_cast<unsigned long long>(cpu_start));

    // ---- run ----
    std::vector<std::uint64_t> frame_cycle = {cpu_start};
    std::size_t next_key = 0;
    std::uint64_t pending_capture = 0;      // frame number being captured
    std::deque<std::uint64_t> capture_queue;
    std::vector<std::string> saved;
    long ref_compared = 0, ref_bad = 0;
    auto last_report = std::chrono::steady_clock::now();
    std::uint64_t last_report_cycle = g_cycle;
    std::uint64_t seen_frames = 0;
    bool stopped = false;

    while (g_cycle - cpu_start < max_cycles) {
        tick();

        if (g_frames != seen_frames) {
            seen_frames = g_frames;
            frame_cycle.push_back(g_cycle);
            std::uint64_t d = g_cycle - frame_cycle[frame_cycle.size() - 2];
            double host = std::chrono::duration<double>(std::chrono::steady_clock::now() - wall_start).count();
            std::printf("[tb] frame %llu at cycle %llu (+%llu cycles = %.2f fps @50 MHz), host %.0f s, %.2f MHz sim\n",
                        static_cast<unsigned long long>(g_frames), static_cast<unsigned long long>(g_cycle),
                        static_cast<unsigned long long>(d), CLK_HZ / static_cast<double>(d), host,
                        static_cast<double>(g_cycle) / host / 1e6);
            std::fflush(stdout);
            if ((save_every && g_frames % save_every == 0) || save_set.count(g_frames) ||
                g_frames == target_frames)
                capture_queue.push_back(g_frames);
        }

        // Keys due at the current frame count.
        while (next_key < keys.size() && keys[next_key].frame <= g_frames) {
            ps2_key(keys[next_key].key, keys[next_key].pressed);
            next_key++;
        }

        // VGA capture state machine.
        if (g_cap_state == 0 && !capture_queue.empty()) {
            pending_capture = capture_queue.front();
            capture_queue.pop_front();
            g_cap_state = 1;
        } else if (g_cap_state == 3) {
            g_cap_state = 0;
            char name[64];
            std::snprintf(name, sizeof name, "/vga_%05llu.ppm", static_cast<unsigned long long>(pending_capture));
            save_ppm(out_dir + name);
            saved.push_back(out_dir + name);
            std::printf("[tb] VGA capture after frame %llu -> %s%s\n",
                        static_cast<unsigned long long>(pending_capture), out_dir.c_str(), name);
            if (g_frames != pending_capture)
                std::printf("WARN: frame %llu presented during the capture\n",
                            static_cast<unsigned long long>(g_frames));
            if (!ref_dir.empty()) {
                std::snprintf(name, sizeof name, "/frame_%05llu.ppm",
                              static_cast<unsigned long long>(pending_capture));
                long bad = compare_ref(ref_dir + name);
                if (bad >= 0) {
                    std::printf("[tb] vs doom_soc %s%s: %ld of %d VGA pixels differ\n", ref_dir.c_str(), name,
                                bad, SCR_W * SCR_H);
                    ref_compared++;
                    ref_bad += bad != 0;
                }
            }
            if (g_frames >= target_frames && capture_queue.empty())
                break;
        }

        if ((t.LEDR & 0x68) != 0) {                         // done, trap, bus fault
            stopped = true;
            break;
        }

        if ((g_cycle & 0xFFFFF) == 0) {
            auto now = std::chrono::steady_clock::now();
            double s = std::chrono::duration<double>(now - last_report).count();
            if (s > 60) {
                std::printf("[tb] cycle %llu, %llu frames, %.2f MHz sim\n",
                            static_cast<unsigned long long>(g_cycle), static_cast<unsigned long long>(g_frames),
                            static_cast<double>(g_cycle - last_report_cycle) / s / 1e6);
                std::fflush(stdout);
                last_report = now;
                last_report_cycle = g_cycle;
            }
        }
    }

    double host = std::chrono::duration<double>(std::chrono::steady_clock::now() - wall_start).count();
    std::printf("\n[tb] stopped at cycle %llu after %llu frames, host %.0f s (%.2f MHz sim)\n",
                static_cast<unsigned long long>(g_cycle), static_cast<unsigned long long>(g_frames), host,
                static_cast<double>(g_cycle) / host / 1e6);
    if (stopped)
        std::printf("[tb] LEDR 0x%03X: done=%d trap=%d bus_fault=%d, last fetch PC 0x%08X\n", t.LEDR,
                    (t.LEDR >> 3) & 1, (t.LEDR >> 5) & 1, (t.LEDR >> 6) & 1, g_last_pc);

    // Frame statistics.
    if (frame_cycle.size() > 1) {
        std::printf("[tb] first frame: %llu cycles after CPU release\n",
                    static_cast<unsigned long long>(frame_cycle[1] - frame_cycle[0]));
        if (ingame_from >= 2 && frame_cycle.size() > ingame_from) {
            std::uint64_t n = frame_cycle.size() - 1 - (ingame_from - 1);
            std::uint64_t c = frame_cycle.back() - frame_cycle[ingame_from - 1];
            double avg = static_cast<double>(c) / static_cast<double>(n);
            std::printf("[tb] in-game frames %llu..%llu: %.1f M cycles/frame average, %.2f fps at 50 MHz\n",
                        static_cast<unsigned long long>(ingame_from),
                        static_cast<unsigned long long>(frame_cycle.size() - 1), avg / 1e6, CLK_HZ / avg);
        }
    }
    std::uint64_t cpu_ext = g_ext_reads + g_ext_fetches;
    std::printf("[tb] CPU SDRAM accesses: %llu fetches, %llu loads, %llu stores; %llu MMIO/fb accesses\n",
                static_cast<unsigned long long>(g_ext_fetches), static_cast<unsigned long long>(g_ext_reads),
                static_cast<unsigned long long>(g_ext_writes), static_cast<unsigned long long>(g_io_accesses));
    std::printf("[tb] SDRAM commands: %ld ACT, %ld READ, %ld WRITE, %ld REF (max REF gap %.0f ns)\n",
                g_sdram->n_act, g_sdram->n_rd, g_sdram->n_wr, g_sdram->n_ref, g_sdram->max_ref_gap);
    if (cpu_ext)
        std::printf("[tb] cache: %.2f%% of CPU reads missed (SDRAM reads / 8 words per line)\n",
                    100.0 * static_cast<double>(g_sdram->n_rd) / 8.0 / static_cast<double>(cpu_ext));

    check(g_frames >= target_frames, "DOOM presented the requested number of frames");
    check((t.LEDR & 0x60) == 0, "no CPU trap (misaligned/illegal), no bus fault");
    check(g_shadow_errors == 0, "shadow memory: every CPU read from SDRAM returned the ideal-memory value");
    std::printf("[tb] shadow check: %llu mismatches\n", static_cast<unsigned long long>(g_shadow_errors));
    check(!saved.empty(), "VGA frames captured");
    if (ref_compared)
        check(ref_bad == 0, "VGA captures identical to doom_soc frames of the same number");
    g_sdram->finish(static_cast<double>(g_cycle) * 20.0);
    std::printf("SDRAM model: CL%d BL%d, %d timing/protocol errors\n", g_sdram->cl, g_sdram->bl, g_sdram->errors);
    check(g_sdram->errors == 0, "real sdram_ctrl: no SDRAM timing or protocol violations");
    std::printf("%s: tb_de1soc_doom (%d failures, %llu frames, %llu cycles)\n", g_failures ? "FAIL" : "PASS",
                g_failures, static_cast<unsigned long long>(g_frames), static_cast<unsigned long long>(g_cycle));
    delete g_top;
    return g_failures ? 1 : 0;
}
