<div align="center">

# DOOM · RISC-V · FPGA Lab

**From a clocked counter to DOOM on a RISC-V soft core — in simulation and on a DE1-SoC FPGA.**

![Status](https://img.shields.io/badge/status-in%20development-d29922?style=flat-square)
![ISA](https://img.shields.io/badge/ISA-RV32IM-283272?style=flat-square)
![RTL](https://img.shields.io/badge/RTL-SystemVerilog-7356bf?style=flat-square)
![Simulation](https://img.shields.io/badge/simulation-Verilator-008080?style=flat-square)
![Environment](https://img.shields.io/badge/environment-Docker-2496ED?style=flat-square)
![Board](https://img.shields.io/badge/board-DE1--SoC-0071C5?style=flat-square)

[Overview](#overview) · [Architecture](#architecture) · [Quick Start](#quick-start) · [DOOM](#doom-demonstration) · [DE1-SoC](#run-on-the-de1-soc-board) · [Validation](#validation) · [Roadmap](#roadmap)

</div>

---

## Overview

An FPGA learning project built around RTL simulation and bare-metal RISC-V
software. It runs classic DOOM (through DoomGeneric) on a PicoRV32 soft
core, first in Verilator and then on a Terasic DE1-SoC board.

The first system boots a compiled C program on PicoRV32, prints through
a memory-mapped console, reads a hardware cycle timer, and renders a
64 × 64 framebuffer test image. The DOOM system extends it with RV32IM,
16–64 MiB RAM, a 320 × 200 framebuffer, keyboard input and WAD access.

**Current milestone:** DOOM boots, shows the menu and plays E1M1 in RTL
simulation, both on the simulation SoC and on the complete DE1-SoC top
level (SDRAM controller, cache, JTAG loader, PS/2 and VGA). Quartus
synthesis and the first run on the physical board are next.

## What Works

| Component | Current implementation |
|---|---|
| RTL learning exercise | 8-bit counter with reset, enable, hold and rollover checks |
| Processor | PicoRV32 configured for RV32I |
| Memory | 1 MiB RAM initialized from a firmware hex image |
| Firmware startup | Stack setup, `.bss` clearing and entry into `main` |
| Console | Memory-mapped output captured by the C++ testbench |
| Timer | Read-only 32-bit cycle counter |
| Framebuffer | 64 × 64 pixels, 32-bit RGB words, 16 KiB |
| Completion | Memory-mapped exit code checked by the testbench |
| Build workflow | Firmware compilation and RTL simulation through Make |
| Execution environment | Docker Desktop with Linux containers on Windows |
| DOOM processor | PicoRV32 RV32IM with fast multiply, divide and barrel shifter |
| DOOM runtime | picolibc, `malloc`, POSIX file layer and DoomGeneric platform port |
| DOOM peripherals | 320 × 200 framebuffer, 64-bit timer, keyboard FIFO, disk or in-memory WAD |
| Cache | 8 KiB direct-mapped, write-through, between CPU and SDRAM |
| Board blocks | SDRAM controller, VGA 640 × 480 scan-out, PS/2 keyboard, UART, JTAG loader |
| Board project | Quartus Prime Lite project for the DE1-SoC (Cyclone V) |

## Architecture

```mermaid
flowchart TD
    CPU["PicoRV32 · RV32I"] <--> RAM["1 MiB RAM · firmware and data"]
    CPU <--> MMIO["Memory-mapped I/O"]
    MMIO --> Console["Console and exit registers"]
    MMIO <--> Timer["32-bit cycle timer"]
    MMIO <--> FB["16 KiB framebuffer"]
    Console --> TB["C++ testbench · output checks and VCD"]
```

The C program is compiled into RISC-V instructions. Verilator builds an
executable model of the hardware, and the simulated processor fetches
and executes those instructions from RAM.

The console is a simulation peripheral in the first system. The board
version sends it to a UART pin.

### DOOM System

```mermaid
flowchart TD
    CPU["PicoRV32 · RV32IM"] <--> Cache["8 KiB cache"]
    Cache <--> RAM["RAM · 16 MiB in simulation, 64 MiB SDRAM on the board"]
    CPU <--> MMIO["Memory-mapped I/O"]
    MMIO --> Console["Console · UART on the board"]
    MMIO <--> Timer["64-bit cycle timer"]
    MMIO <--> Keys["Keyboard FIFO · PS/2 on the board"]
    MMIO --> FB["320 × 200 framebuffer · VGA on the board"]
    MMIO <--> Disk["WAD access · testbench disk or image in SDRAM"]
```

Two top levels share this design:

- `rtl/doom_soc.sv` is the simulation SoC. Its RAM is an internal array
  and the testbench serves the WAD through a disk interface.
- `rtl/doom_core.sv` with `rtl/board/de1soc/de1soc_top.sv` is the board
  design. It uses the SDRAM controller, and a JTAG loader writes the
  firmware and WAD into SDRAM before the CPU starts.

### Memory Map

| Address | Resource | Access |
|---|---|---|
| `0x00000000–0x000FFFFF` | 1 MiB RAM | Instruction fetches and data reads/writes |
| `0x10000000` | Console | Byte or word write; low byte is emitted |
| `0x10000004` | Exit register | Word write; zero indicates firmware success |
| `0x10000008` | Cycle timer | Read |
| `0x20000000–0x20003FFF` | 16 KiB framebuffer | Data reads/writes |
| Other addresses | Unmapped | Reported as a bus fault |

Program RAM has been expanded to 1 MiB, with matching RTL addressing,
linker configuration and HEX image generation. The existing timer and
4,096-pixel framebuffer tests pass with this configuration. This verifies
the current firmware workflow; it is not an exhaustive RAM test.

Test log: [1 MiB RAM simulation](docs/evidence/ram-1mib-simulation.log).

### DOOM Memory Map

| Address | Resource | Access |
|---|---|---|
| `0x00000000–0x00FFFFFF` | 16 MiB RAM (simulation SoC) | Firmware, heap and stack |
| `0x00000000–0x03FFFFFF` | 64 MiB SDRAM (board and board simulation) | Firmware below 32 MiB |
| `0x02000000` | WAD image in SDRAM (board) | Magic `WAD0`, size, data at `0x02000010` |
| `0x10000000` | Console | Write |
| `0x10000004` | Exit register | Write |
| `0x10000008` / `0x1000000C` | 64-bit cycle timer, low / high word | Read low first |
| `0x10000010` | Keyboard event | Read: bit 31 valid, bit 8 pressed, bits 7–0 DOOM key |
| `0x10000014` | Frame present | Write |
| `0x10000020–0x10000030` | Disk size, offset, address, length, command (simulation) | Read/write |
| `0x20000000–0x2003FFFF` | 320 × 200 framebuffer, `0x00RRGGBB` words | Write |

The timer increments once per rising clock edge after reset is released.
It counts cycles, not milliseconds, and wraps at 32 bits.

## Quick Start

### Requirements

- Git
- Docker Desktop configured for Linux containers
- Internet access for the initial clone and image build

The commands below use **Windows CMD**.

### Clone and Build

```bat
git clone --recurse-submodules https://github.com/Fereydun433/doom-riscv-fpga-lab.git
cd doom-riscv-fpga-lab
docker build -t doom-fpga-lab .
```

For an existing checkout, initialize its dependencies with:

```bat
git submodule update --init --recursive
```

### Run the RISC-V System

From the project root:

```bat
docker run --rm --mount "type=bind,source=%cd%,target=/work" doom-fpga-lab make sim-riscv
```

The command compiles the firmware, generates its RAM image, builds the
RTL simulator, and runs the testbench.

Expected output:

```text
Hello RISC-V
Timer OK
Frame OK
PASS: timer and 4096 framebuffer pixels, exit=0.
```

The bind mount makes the current source files available inside Docker
and preserves generated outputs on the host.

### Run DOOM in Simulation

DOOM needs a WAD file, which is not part of the repository. The free
[Freedoom](https://freedoom.github.io/) Phase 1 WAD works. Place it at
`build/wad/freedoom1.wad`, or pass another path with `WAD=`.

```bat
docker run --rm --mount "type=bind,source=%cd%,target=/work" doom-fpga-lab make sim-doom FRAMES=80 SAVE_EVERY=5 KEYS=sim/keys/new_game.txt
docker run --rm --mount "type=bind,source=%cd%,target=/work" doom-fpga-lab make doom-png
```

The key script presses keys at given frame numbers to start a new game.
Frames are saved to `build/doom/` and converted to PNG.

Expected output ends with:

```text
PASS: 80 DOOM frame(s) presented.
```

To run DOOM on the complete DE1-SoC top level, with the SDRAM controller,
cache, PS/2 and VGA, use:

```bat
docker run --rm --mount "type=bind,source=%cd%,target=/work" doom-fpga-lab make -f rtl/board/board.mk sim-de1soc-doom
```

### Run on the DE1-SoC Board

The design targets the Terasic DE1-SoC (Cyclone V `5CSEMA5F31C6`) with
Quartus Prime Lite. In short:

1. Build the board firmware: `make doom-fw-board` gives `build/doom-board/doom.bin`.
2. Open `rtl/board/de1soc/doom_de1soc.qpf` in Quartus and compile.
3. Program `output_files/doom_de1soc.sof` with the Programmer over USB-Blaster II.
4. Load the firmware and WAD into SDRAM and start the CPU:
   `scripts\de1soc\load.bat build\doom-board\doom.bin freedoom1.wad`
5. Connect a VGA monitor and a PS/2 keyboard.

The full step-by-step guide, LED and HEX status codes and troubleshooting
are in [docs/DE1SOC.md](docs/DE1SOC.md) (Persian:
[docs/DE1SOC.fa.md](docs/DE1SOC.fa.md)). The board steps have not yet been
run on hardware.

### Run the Counter Exercise

```bat
docker run --rm --mount "type=bind,source=%cd%,target=/work" doom-fpga-lab make sim
```

Expected output:

```text
PASS: reset, increment, hold, rollover.
```

## Build and Output Files

| File | Purpose |
|---|---|
| `build/riscv/hello.elf` | Linked RISC-V executable |
| `build/riscv/hello.bin` | Raw firmware image |
| `build/riscv/hello.hex` | RAM initialization: 262144 hexadecimal words |
| `build/riscv/obj_dir/Vhello_soc` | Executable RTL simulator |
| `build/riscv/hello_soc.vcd` | System waveform, generated with `+trace` |
| `build/riscv/framebuffer.ppm` | Captured framebuffer image |
| `build/riscv/framebuffer.png` | Image converted by `scripts/frame_to_png.py` |
| `build/tick_counter.vcd` | Counter waveform |
| `build/doom/doom.bin` | DOOM firmware for the simulation SoC |
| `build/doom/frame_NNNNN.ppm` / `.png` | DOOM frames captured from the framebuffer |
| `build/doom-board/doom.bin` | DOOM firmware for the DE1-SoC (WAD in SDRAM) |
| `build/doom-board/wad.img` | WAD with loader header |
| `build/board/de1soc/doom/` | VGA frames from the board-level DOOM simulation |
| `rtl/board/de1soc/output_files/doom_de1soc.sof` | FPGA bitstream produced by Quartus |

The earlier timer-only milestone produced a **476-byte binary** with
GCC 13.2.0 and `-O0`, using 64 KiB RAM. The current framebuffer firmware
produced a **904-byte binary** with 1 MiB RAM. The RAM image is padded
to the configured capacity; firmware size and RAM capacity are different
measurements.

## Validation

The following results were observed locally on Windows using Docker
Desktop and Verilator:

- Counter: synchronous reset, increment, disabled hold and rollover passed.
- RISC-V boot: the expected console text and zero exit code were observed.
- Timer: firmware successfully read the counter and detected an elapsed
  interval of at least 1000 cycles.
- Framebuffer: firmware verified all 4,096 pixels and the testbench exported the image.
- RAM expansion: the existing firmware and framebuffer tests passed with 1 MiB RAM.
- Automated build: `make sim-riscv` completed successfully.
- DOOM: the simulation SoC presented 80 frames from the menu into E1M1.
  The first frame arrives after about 124 million cycles; in-game frames
  take about 20 million cycles.
- SDRAM controller: 476,481 random accesses against a timing-checking
  SDRAM model with no data errors and no timing violations.
- Board blocks: VGA timing, PS/2 decoding, UART bit timing and the
  dual-clock framebuffer passed their testbenches.
- DE1-SoC top level: firmware loaded through the emulated JTAG loader,
  SDRAM test, PS/2 key and VGA frame checks passed.
- DOOM on the DE1-SoC top level: 40 frames into E1M1 with the cache and the
  real SDRAM controller; 0 SDRAM timing errors and 0 shadow-memory
  mismatches over 219 million reads. In-game frames take about 26.8 million
  cycles, about 1.9 frames per second at 50 MHz.

The testbench also checks for CPU traps, bus faults, unexpected console
output, nonzero exit codes and simulation timeout.

These are integration smoke tests. Full ISA compliance, exhaustive RAM
testing, Quartus synthesis and timing, and operation on the physical board
remain outside the current validation.

### Recorded Evidence

- [Counter simulation log](docs/evidence/counter-simulation.log)
- [Counter waveform review](docs/evidence/counter-waveform-review.md)
- [Initial RISC-V boot log](docs/evidence/riscv-hello.log)
- [RISC-V timer log](docs/evidence/riscv-timer.log)
- [Framebuffer simulation log](docs/evidence/framebuffer-simulation.log)
- [1 MiB RAM simulation log](docs/evidence/ram-1mib-simulation.log)
- [DOOM simulation log](docs/evidence/doom-simulation.log)
- [DOOM on the DE1-SoC top level, simulation log](docs/evidence/de1soc-doom-simulation.log)

![Verified counter waveforms](docs/evidence/counter-waveforms.png)

The CPU testbench uses a 10 ns simulated clock period. This setting does
not establish an achievable FPGA clock frequency or host simulation speed.

## Repository Layout

| Location | Purpose |
|---|---|
| `rtl/` | Counter and system RTL |
| `sim/` | C++ testbenches and Verilator warning configuration |
| `firmware/hello/` | C firmware, assembly startup and linker script |
| `scripts/bin2hex.py` | Binary-to-RAM-image conversion |
| `third_party/picorv32/` | Upstream processor submodule |
| `third_party/doomgeneric/` | Upstream DOOM port submodule |
| `scripts/frame_to_png.py` | PPM-to-PNG conversion using the Python standard library |
| `rtl/doom_soc.sv` | DOOM simulation SoC |
| `rtl/doom_core.sv`, `rtl/cache.sv` | Synthesizable DOOM core and cache |
| `rtl/board/` | SDRAM, VGA, PS/2, UART and framebuffer blocks |
| `rtl/board/de1soc/` | DE1-SoC top level, JTAG loader and Quartus project |
| `firmware/doom/` | DoomGeneric platform port, system calls and linker scripts |
| `sim/tb_doom_soc.cpp`, `sim/board/` | DOOM and board testbenches, SDRAM model |
| `sim/keys/` | Key scripts for simulated keyboard input |
| `scripts/de1soc/` | JTAG load script for Quartus |
| `scripts/make_wad_image.py` | WAD image with loader header |
| `docs/evidence/` | Recorded logs, waveforms and framebuffer image |
| `Makefile` | Build and simulation targets |
| `Dockerfile` | Linux tool environment |

## Framebuffer demonstration

The simulated PicoRV32 system runs bare-metal C firmware that draws
a 64 × 64 color pattern into a memory-mapped framebuffer.

| Property | Value |
| --- | --- |
| Resolution | 64 × 64 pixels |
| Pixel format | 32-bit word, `0x00RRGGBB` |
| Framebuffer capacity | 16 KiB, separate from the 1 MiB program RAM |
| Address range | `0x20000000`–`0x20003FFF` |

The firmware writes and verifies all 4,096 pixels. The C++ testbench
captures framebuffer read responses and exports a PPM image after
checking the console output, exit code and pixel coverage. A Python
script converts the PPM file to PNG using only the standard library.

![Framebuffer generated by the simulated RISC-V system](docs/evidence/framebuffer.png)

### Reproduce on Windows CMD

Run these commands from the project root with Docker Desktop running:

```bat
docker run --rm --mount "type=bind,source=%cd%,target=/work" doom-fpga-lab make sim-riscv
docker run --rm --mount "type=bind,source=%cd%,target=/work" doom-fpga-lab python3 scripts/frame_to_png.py
```

The generated image is saved to `build/riscv/framebuffer.png`.
Each simulation run removes previous generated images, so run the
conversion script again after simulation.

Waveform tracing is optional. After building the simulator, enable it with:

```bat
docker run --rm --mount "type=bind,source=%cd%,target=/work" doom-fpga-lab ./build/riscv/obj_dir/Vhello_soc +trace
```

This milestone demonstrated framebuffer access in RTL simulation. The
DOOM milestone below builds on it.

## DOOM demonstration

DoomGeneric runs as bare-metal firmware on the simulated PicoRV32 system.
The images below are 320 × 200 frames captured from the framebuffer,
using the Freedoom Phase 1 WAD.

| Menu | Start of E1M1 | Walking and firing |
| --- | --- | --- |
| ![DOOM menu](docs/evidence/doom-menu.png) | ![E1M1 start](docs/evidence/doom-e1m1-start.png) | ![E1M1 walking and firing](docs/evidence/doom-e1m1-walk-fire.png) |

The same firmware, built for the board, also runs on the complete DE1-SoC
top level in simulation. This frame was captured from the VGA output pins:

![DOOM on the DE1-SoC top level, captured from VGA](docs/evidence/de1soc-doom-vga-e1m1.png)

| Property | Simulation SoC | DE1-SoC design |
| --- | --- | --- |
| Memory | 16 MiB internal RAM | 64 MiB SDRAM with 8 KiB cache |
| WAD access | Testbench disk interface | Image in SDRAM loaded over JTAG |
| Display | Framebuffer capture | VGA 640 × 480, 320 × 200 scaled 2× |
| Input | Key script | PS/2 keyboard |
| In-game frame | ~20 M cycles | ~26.8 M cycles (~1.9 fps at 50 MHz) |

These are simulation results. Frame rates on the board are estimates until
the design is measured on hardware.

## Roadmap

- [x] Establish a Docker-based RTL simulation environment.
- [x] Verify a clocked counter and inspect its waveform.
- [x] Boot a bare-metal C program on PicoRV32.
- [x] Implement a memory-mapped console and exit register.
- [x] Automate firmware compilation and simulation.
- [x] Add and exercise a memory-mapped cycle timer.
- [x] Define a DOOM memory budget and software runtime.
- [x] Provide a software time service with defined units.
- [x] Implement a framebuffer and render a test image.
- [x] Expand program RAM to 1 MiB and rerun the integration tests.
- [x] Check expanded RAM addressing for aliasing.
- [x] Add keyboard input and game-data access.
- [x] Integrate DoomGeneric and produce the first game frame.
- [x] Demonstrate scripted gameplay and measure simulation performance.
- [x] Write the DE1-SoC design: SDRAM, cache, VGA, PS/2, UART and JTAG loader.
- [x] Run DOOM on the complete DE1-SoC top level in simulation.
- [ ] Compile and close timing in Quartus.
- [ ] Run DOOM on the physical DE1-SoC board.

## Upstream Projects and Attribution

This project integrates existing open-source components with custom
hardware, firmware, build scripts and simulation checks.

| Project | Role | Recorded revision |
|---|---|---|
| [PicoRV32](https://github.com/YosysHQ/picorv32) | RISC-V processor core | `ef203c2b0a3fb793280f5114941416c425c5b461` |
| [DoomGeneric](https://github.com/ozkl/doomgeneric) | DOOM engine with the platform interface used by the port | `dcb7a8dbc7a16ce3dda29382ac9aae9d77d21284` |
| [picolibc](https://github.com/picolibc/picolibc) | C library for the DOOM firmware | Version supplied by the build environment |
| [Freedoom](https://freedoom.github.io/) | Free game data used for testing (not included) | Phase 1, 0.13.0 |
| [Verilator](https://verilator.org/) | RTL simulation tool | Version supplied by the build environment |

The DOOM engine was created by id Software and developed further by
source-port contributors. PicoRV32 is maintained by its upstream authors
and contributors.

The project's work focuses on learning, system integration, firmware,
verification and documentation.

## License

Original project code is distributed under **GPL-2.0-only**.
See [LICENSE](LICENSE) and [NOTICE.md](NOTICE.md).

Upstream components retain their own licenses, including PicoRV32's ISC
license. Game WAD files are supplied separately and are not included.

---

Maintained by [Fereydun433](https://github.com/Fereydun433).
