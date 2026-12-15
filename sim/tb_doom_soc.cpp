// Testbench for the DOOM system-on-chip.
//
// Options:
//   +firmware=PATH     raw firmware binary loaded at address 0
//   +wad=PATH          WAD file served through the disk interface
//   +memdisk-wad=PATH  preload a WAD image at 0x02000000 for the board
//                      firmware (-DSOC_MEMDISK). PATH is either an image
//                      from scripts/make_wad_image.py ('WAD0' header) or a
//                      plain WAD, which gets the header added here.
//   +frames=N          stop with success after N presented frames
//   +save-every=N      save every Nth frame (default 1)
//   +keys=PATH         key script: lines of "FRAME down|up KEYCODE"
//   +max-cycles=N      fail after N clock cycles (0 = no limit)
//   +out=DIR           output directory for frame images
//   +profile=PATH      sample instruction fetch addresses into PATH
//   +trace             write a VCD waveform (very large; short runs only)
#include "Vdoom_soc.h"
#include "Vdoom_soc___024root.h"
#include "verilated.h"
#include "verilated_vcd_c.h"

#include <chrono>
#include <cstdint>
#include <cstdio>
#include <fstream>
#include <iostream>
#include <map>
#include <sstream>
#include <string>
#include <vector>

namespace {

constexpr std::uint32_t MEMDISK_BASE = 0x02000000u;
constexpr std::uint32_t MEMDISK_MAGIC = 0x30444157u;   // "WAD0"
constexpr int FB_WIDTH = 320;
constexpr int FB_HEIGHT = 200;

struct KeyEvent {
    std::uint64_t frame;
    bool pressed;
    unsigned key;
};

bool read_file(const std::string &path, std::vector<std::uint8_t> &data)
{
    std::ifstream file(path, std::ios::binary);
    if (!file)
        return false;
    data.assign(std::istreambuf_iterator<char>(file), {});
    return true;
}

std::vector<KeyEvent> read_keys(const std::string &path)
{
    std::vector<KeyEvent> events;
    std::ifstream file(path);
    std::string line;
    while (std::getline(file, line)) {
        if (line.empty() || line[0] == '#')
            continue;
        std::istringstream fields(line);
        KeyEvent event{};
        std::string action;
        fields >> event.frame >> action >> event.key;
        if (!fields || (action != "down" && action != "up")) {
            std::cerr << "WARN: ignoring key line: " << line << '\n';
            continue;
        }
        event.pressed = action == "down";
        events.push_back(event);
    }
    return events;
}

} // namespace

int main(int argc, char **argv)
{
    std::string firmware_path = "build/doom/doom.bin";
    std::string wad_path;
    std::string memdisk_path;
    std::string keys_path;
    std::string out_dir = "build/doom";
    std::string profile_path;
    std::uint64_t target_frames = 1;
    std::uint64_t save_every = 1;
    std::uint64_t max_cycles = 0;
    bool tracing = false;

    for (int i = 1; i < argc; i++) {
        std::string arg = argv[i];
        auto value = [&](const char *prefix) -> const char * {
            std::size_t n = std::string(prefix).size();
            return arg.rfind(prefix, 0) == 0 ? arg.c_str() + n : nullptr;
        };
        if (const char *v = value("+firmware=")) firmware_path = v;
        else if (const char *v = value("+wad=")) wad_path = v;
        else if (const char *v = value("+memdisk-wad=")) memdisk_path = v;
        else if (const char *v = value("+keys=")) keys_path = v;
        else if (const char *v = value("+out=")) out_dir = v;
        else if (const char *v = value("+frames=")) target_frames = std::stoull(v);
        else if (const char *v = value("+save-every=")) save_every = std::stoull(v);
        else if (const char *v = value("+max-cycles=")) max_cycles = std::stoull(v);
        else if (const char *v = value("+profile=")) profile_path = v;
        else if (arg == "+trace") tracing = true;
    }
    if (save_every == 0)
        save_every = 1;

    std::vector<std::uint8_t> firmware;
    if (!read_file(firmware_path, firmware)) {
        std::cerr << "FAIL: firmware file is missing: " << firmware_path << '\n';
        return 1;
    }

    std::vector<std::uint8_t> wad;
    if (!wad_path.empty() && !read_file(wad_path, wad)) {
        std::cerr << "FAIL: WAD file is missing: " << wad_path << '\n';
        return 1;
    }

    std::vector<std::uint8_t> memdisk;
    if (!memdisk_path.empty()) {
        if (!read_file(memdisk_path, memdisk)) {
            std::cerr << "FAIL: memdisk WAD is missing: " << memdisk_path
                      << '\n';
            return 1;
        }
        auto le32 = [&](std::size_t at) {
            return std::uint32_t(memdisk[at]) |
                   std::uint32_t(memdisk[at + 1]) << 8 |
                   std::uint32_t(memdisk[at + 2]) << 16 |
                   std::uint32_t(memdisk[at + 3]) << 24;
        };
        bool is_image = memdisk.size() >= 16 && le32(0) == MEMDISK_MAGIC;
        if (is_image && le32(4) + 16ull > memdisk.size()) {
            std::cerr << "FAIL: memdisk image is truncated\n";
            return 1;
        }
        if (!is_image) {
            std::uint32_t size = static_cast<std::uint32_t>(memdisk.size());
            std::vector<std::uint8_t> header(16, 0);
            for (int b = 0; b < 4; b++) {
                header[b] = (MEMDISK_MAGIC >> (8 * b)) & 255u;
                header[4 + b] = (size >> (8 * b)) & 255u;
            }
            memdisk.insert(memdisk.begin(), header.begin(), header.end());
        }
    }

    std::vector<KeyEvent> keys;
    if (!keys_path.empty())
        keys = read_keys(keys_path);
    std::size_t next_key = 0;

    VerilatedContext context;
    context.commandArgs(argc, argv);
    context.traceEverOn(tracing);

    Vdoom_soc dut{&context};
    auto &root = *dut.rootp;
    VerilatedVcdC trace;
    if (tracing) {
        dut.trace(&trace, 2);
        trace.open((out_dir + "/doom_soc.vcd").c_str());
    }

    // Load firmware directly into RAM; unused RAM is filled with a marker.
    auto &ram = root.doom_soc__DOT__ram;
    const std::uint32_t ram_bytes = static_cast<std::uint32_t>(
        sizeof ram.m_storage / sizeof ram.m_storage[0] * 4u);
    std::cout << "[tb] RAM " << (ram_bytes >> 20) << " MiB\n";
    if (firmware.size() > ram_bytes) {
        std::cerr << "FAIL: firmware does not fit in RAM\n";
        return 1;
    }
    for (std::uint32_t word = 0; word < ram_bytes / 4; word++)
        ram[word] = 0xa5a5a5a5u;
    for (std::size_t offset = 0; offset < firmware.size(); offset += 4) {
        std::uint32_t word = 0;
        for (std::size_t b = 0; b < 4 && offset + b < firmware.size(); b++)
            word |= std::uint32_t(firmware[offset + b]) << (8 * b);
        ram[offset / 4] = word;
    }

    auto write_ram_byte = [&](std::uint32_t addr, std::uint8_t value) {
        std::uint32_t &word = ram[addr >> 2];
        unsigned shift = (addr & 3u) * 8u;
        word = (word & ~(0xffu << shift)) | (std::uint32_t(value) << shift);
    };

    if (!memdisk.empty()) {
        if (MEMDISK_BASE + std::uint64_t(memdisk.size()) > ram_bytes) {
            std::cerr << "FAIL: memdisk image (" << memdisk.size()
                      << " bytes) does not fit in RAM above 0x02000000\n";
            return 1;
        }
        for (std::size_t i = 0; i < memdisk.size(); i++)
            write_ram_byte(MEMDISK_BASE + static_cast<std::uint32_t>(i),
                           memdisk[i]);
        std::cout << "[tb] memdisk image " << memdisk.size()
                  << " bytes at 0x02000000\n";
    }

    dut.disk_size = static_cast<std::uint32_t>(wad.size());
    dut.key_push = 0;
    dut.key_event = 0;

    std::uint64_t cycles = 0;
    auto tick = [&]() {
        dut.clk = 0;
        dut.eval();
        if (tracing)
            trace.dump(context.time());
        context.timeInc(5);
        dut.clk = 1;
        dut.eval();
        if (tracing)
            trace.dump(context.time());
        context.timeInc(5);
        cycles++;
    };

    dut.resetn = 0;
    for (int i = 0; i < 8; ++i)
        tick();
    dut.resetn = 1;

    std::uint64_t frames = 0;
    std::map<std::uint32_t, std::uint64_t> profile;
    bool passed = false;
    bool disk_error = false;
    auto wall_start = std::chrono::steady_clock::now();
    auto last_frame_wall = wall_start;
    std::uint64_t last_frame_cycles = 0;

    auto save_frame = [&](std::uint64_t number) {
        char name[64];
        std::snprintf(name, sizeof name, "/frame_%05llu.ppm",
                      static_cast<unsigned long long>(number));
        std::ofstream image(out_dir + name, std::ios::binary);
        image << "P6\n" << FB_WIDTH << ' ' << FB_HEIGHT << "\n255\n";
        auto &fb = root.doom_soc__DOT__framebuffer;
        for (int i = 0; i < FB_WIDTH * FB_HEIGHT; i++) {
            std::uint32_t pixel = fb[i];
            image.put(static_cast<char>((pixel >> 16) & 255u));
            image.put(static_cast<char>((pixel >> 8) & 255u));
            image.put(static_cast<char>(pixel & 255u));
        }
    };

    while (!context.gotFinish()) {
        // Deliver key events scheduled for the current frame count.
        dut.key_push = 0;
        if (next_key < keys.size() && keys[next_key].frame <= frames) {
            dut.key_push = 1;
            dut.key_event = (keys[next_key].pressed ? 0x100u : 0u) |
                            (keys[next_key].key & 0xffu);
            next_key++;
        }

        tick();

        if (!profile_path.empty() && (cycles & 255u) == 0 &&
            dut.mem_valid && dut.mem_instr)
            profile[dut.mem_addr]++;

        if (dut.console_valid)
            std::cout << static_cast<char>(dut.console_data) << std::flush;

        if (dut.disk_req) {
            std::uint64_t offset = dut.disk_offset;
            std::uint64_t addr = dut.disk_addr;
            std::uint64_t len = dut.disk_len;
            if (offset + len > wad.size() || addr + len > ram_bytes) {
                std::cerr << "FAIL: disk read out of range: offset=" << offset
                          << " addr=0x" << std::hex << addr << std::dec
                          << " len=" << len << '\n';
                disk_error = true;
                break;
            }
            for (std::uint64_t i = 0; i < len; i++)
                write_ram_byte(static_cast<std::uint32_t>(addr + i),
                               wad[offset + i]);
        }

        if (dut.frame_valid) {
            frames++;
            auto now = std::chrono::steady_clock::now();
            double seconds =
                std::chrono::duration<double>(now - last_frame_wall).count();
            std::cout << "[tb] frame " << frames << " at cycle " << cycles
                      << " (+" << (cycles - last_frame_cycles) << " cycles, "
                      << seconds << " s host)\n"
                      << std::flush;
            last_frame_wall = now;
            last_frame_cycles = cycles;
            if (frames % save_every == 0 || frames == target_frames)
                save_frame(frames);
            if (frames >= target_frames) {
                passed = true;
                break;
            }
        }

        if (dut.bus_fault) {
            std::cerr << "FAIL: bus fault at 0x" << std::hex << dut.fault_addr
                      << std::dec << '\n';
            break;
        }
        if (dut.trap) {
            std::cerr << "FAIL: CPU trap at cycle " << cycles << '\n';
            break;
        }
        if (dut.done) {
            std::cerr << "FAIL: firmware exited with code " << dut.exit_code
                      << " after " << frames << " frames\n";
            break;
        }
        if (max_cycles != 0 && cycles >= max_cycles) {
            std::cerr << "FAIL: cycle limit reached after " << frames
                      << " frames (bus: valid=" << int(dut.mem_valid)
                      << " instr=" << int(dut.mem_instr) << " addr=0x"
                      << std::hex << dut.mem_addr << std::dec << ")\n";
            break;
        }
    }

    double total = std::chrono::duration<double>(
        std::chrono::steady_clock::now() - wall_start).count();
    std::cout << "[tb] " << cycles << " cycles in " << total << " s ("
              << (total > 0 ? cycles / total / 1e6 : 0) << " MHz simulated)\n";

    if (!profile_path.empty()) {
        std::ofstream out(profile_path);
        for (const auto &entry : profile)
            out << std::hex << entry.first << ' ' << std::dec
                << entry.second << '\n';
    }

    if (passed && !disk_error)
        std::cout << "PASS: " << frames << " DOOM frame(s) presented.\n";

    dut.final();
    if (tracing)
        trace.close();
    return passed && !disk_error ? 0 : 1;
}
