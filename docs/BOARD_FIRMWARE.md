# DOOM firmware for the DE1-SoC

The board build runs the same DoomGeneric port as `make sim-doom`, but reads
the WAD from SDRAM instead of the testbench disk device. A JTAG loader
writes the firmware and a WAD image into the 64 MiB SDRAM before the CPU
leaves reset.

## Memory map

| Address        | Size   | Contents                                        |
|----------------|--------|-------------------------------------------------|
| `0x00000000`   | 2 MiB  | code and read-only data (`doom.bin` loaded at 0) |
| `0x00200000`   | 30 MiB | data, bss, heap; 1 MiB stack at the top         |
| `0x02000000`   | 32 MiB | WAD image (below)                               |
| `0x10000000`   |        | MMIO, unchanged from `rtl/doom_soc.sv`          |
| `0x20000000`   |        | framebuffer                                     |

The layout is in `firmware/doom/doom_board.ld`; the link fails if the
program would reach `0x02000000`.

WAD image at `0x02000000` (little endian):

| Offset | Field                         |
|--------|-------------------------------|
| +0     | u32 magic `0x30444157` ("WAD0") |
| +4     | u32 WAD size in bytes         |
| +8     | 8 bytes zero padding          |
| +16    | WAD data (`0x02000010`)       |

If the magic or size is wrong, the firmware prints
`FATAL: no WAD image in SDRAM at 0x02000000 ...` on the console and exits
with code 1.

## Building

```sh
make doom-fw-board                 # build/doom-board/doom.bin and doom.elf
make doom-wad-image WAD=path.wad   # build/doom-board/wad.img
# or directly:
python3 scripts/make_wad_image.py freedoom1.wad wad.img
```

Load `doom.bin` at `0x00000000` and `wad.img` at `0x02000000`, then release
the CPU reset. Freedoom Phase 1 (28.8 MB) ends at about `0x03B76000`.

## How the WAD is read

`-DSOC_MEMDISK` switches `firmware/doom/soc.h` from the disk device to the
SDRAM image. `firmware/doom/w_file_rvsoc.c` checks the WAD directory and, if
every lump is 4-byte aligned, sets `wad_file_t.mapped`, so `W_CacheLumpNum`
returns pointers straight into the image (the path Chocolate Doom uses for
mmap'ed WADs): no lump is copied into the zone heap. PicoRV32 traps on
misaligned loads, so a WAD with unaligned lumps falls back to `memcpy` per
read. All Freedoom 0.13 lumps are aligned; `make_wad_image.py` reports
unaligned lumps if there are any.

## Simulating the board configuration

```sh
make sim-doom-board FRAMES=40 SAVE_EVERY=10 KEYS=sim/keys/new_game.txt
make sim-doom-board MEM_WAIT=10 CACHE_LINES=256 FRAMES=40   # with cache
```

This builds `doom_soc` with `RAM_WORDS=16 Mi` (64 MiB), `MEM_WAIT` wait
states on every RAM access (default 10, roughly SDRAM through an Avalon
controller at 50 MHz) and an optional cache, each combination in its own
`build/doom-board/obj_w<wait>_c<lines>x<words>` directory. The testbench
loads the image at `0x02000000` with `+memdisk-wad=PATH` (an image or a
plain WAD; a plain WAD gets the header added). The existing `sim-doom`
target is unchanged: 16 MiB RAM, no wait states, no cache.

## Measured frame cost

Board firmware, Freedoom Phase 1, `sim/keys/new_game.txt`, 40 frames,
Verilator 5.020. Cycles per frame are averages; in-game frames (21-40) are
E1M1 while walking and firing. fps is at the 50 MHz CPU clock.

| RAM model                          | first frame | title frame | in-game frame | in-game fps |
|------------------------------------|------------:|------------:|--------------:|------------:|
| no wait states (on-chip RAM)       |     122.5 M |      13.7 M |        21.2 M |        2.4 |
| MEM_WAIT=10, no cache              |     444.6 M |      50.3 M |        76.9 M |        0.65 |
| MEM_WAIT=10, 8 KiB cache (256x8)   |     170.1 M |      15.9 M |        27.0 M |        1.85 |
| MEM_WAIT=10, 16 KiB cache (512x8)  |     165.1 M |      15.9 M |        26.0 M |        1.9 |
| MEM_WAIT=10, 32 KiB cache (1024x8) |     162.1 M |      15.8 M |        25.2 M |        2.0 |

Without a cache, SDRAM latency makes DOOM about 3.6 times slower. The
cache (`rtl/cache.sv`) recovers most of it: 8 KiB gets within 27 % of
zero-wait RAM. Bigger caches help only a little; the remaining gap comes
from line fills and from write-through stores, each of which pays the full
wait.

`rtl/cache.sv` is direct-mapped, write-through, no-write-allocate, shared
by instructions and data. Hits take the same time as on-chip RAM. A miss
fetches the whole line (the first word pays `MEM_WAIT`, the rest are
flagged as burst and pay none) and then returns the requested word. Data
and tags are block-RAM friendly (one synchronous read port, one write
port). Its `invalidate` input clears all lines in one cycle; `doom_soc`
drives it from the disk request because the testbench disk copy writes
RAM behind the cache.

## DOOM on the board RTL (`sim-de1soc-doom`)

```sh
make -f rtl/board/board.mk sim-de1soc-doom            # 30 frames, ~3 min
make -f rtl/board/board.mk sim-de1soc-doom DOOM_FRAMES=40 \
    DOOM_REF_DIR=build/doom-board                     # compare with doom_soc
```

This is the closest test to the board: `de1soc_top` (the Quartus top
level, unchanged) with `doom_core` and its 8 KiB cache, the real
`sdram_ctrl.sv`, the timing-checking SDRAM model, `jtag_loader` behind the
emulated Virtual JTAG, the PS/2 receiver, the UART and `vga_scanout`. The
testbench (`sim/board/tb_de1soc_doom.cpp`):

1. writes the first 4 KiB of `doom.bin` through the JTAG loader, preloads
   the rest and `wad.img` straight into the SDRAM model (a full 29 MB JTAG
   load would take hours of simulation), reads words of both parts back
   over JTAG (this also checks the preload address mapping) and releases
   the CPU, like `load.tcl`;
2. sends the key script (`DOOM_KEYS`, default `sim/keys/new_game.txt`) as
   PS/2 scancodes on `PS2_CLK`/`PS2_DAT` when the presented-frame count
   reaches each line's frame number;
3. captures the next complete 640x480 VGA frame from the VGA pins after
   selected frames (`DOOM_SAVE_EVERY`, `DOOM_SAVE`) to
   `build/board/de1soc/doom/vga_NNNNN.{ppm,png}`; with `DOOM_REF_DIR` the
   320x200 picture in the letterbox is compared with the `doom_soc` frame
   of the same number;
4. checks: no trap (misaligned or illegal instruction), no bus fault, 0
   SDRAM timing/protocol errors, and a shadow memory: every CPU load and
   fetch from SDRAM is compared with an ideal memory that sees the same
   stores (catches cache coherence, byte-lane and controller data errors).

Result (Verilator 5.020, 5.4 MHz simulated on the host, 40 frames in
3.3 min; log in `docs/evidence/de1soc-doom-simulation.log`, VGA capture of
frame 40 in `docs/evidence/de1soc-doom-vga-e1m1.png`):

| | cycles | fps at 50 MHz |
|---|---:|---:|
| CPU release to first frame (init, WAD directory, title) | 151.0 M | |
| title screen frame | 14.6 M | 3.4 |
| E1M1 in-game frame (frames 22-40, walking and firing) | 26.8 M | 1.86 |

- Title frames 1-3 are pixel-identical to `doom_soc` (`make sim-doom-board
  MEM_WAIT=0 FRAMES=3`); later frames depend on how many game tics fit
  in a frame, which depends on memory speed, so they are not compared.
- Shadow memory: 0 mismatches over 219 M CPU reads and 12 M stores.
- Cache: about 1.6 % of CPU reads miss (SDRAM READ commands / 8). The
  real controller is about as fast as the `MEM_WAIT=10` model above
  (26.8 M vs 27.0 M cycles per in-game frame).
- 0 SDRAM model errors; longest gap between refreshes 7.56 us.

### Cache in `doom_core`

`doom_core` instantiates `rtl/cache.sv` (parameters `CACHE_LINES = 256`,
`CACHE_LINE_WORDS = 8`: 8 KiB; `CACHE_LINES = 0` removes it) between
PicoRV32 and the external memory port. Only addresses below 64 MiB (SDRAM)
go through it; MMIO and the framebuffer window are decoded before it and
never cached. The cache is invalidated in every cycle in which the CPU is
not running (reset, or the JTAG loader owns SDRAM), so nothing the loader
writes can be hidden by a stale line. Handover to the loader waits until
the cache is idle (a line fill or write-through is always finished).
Data and tags are inferred RAM with one registered read port and one write
port (8 + 1 M10K blocks in Cyclone V); valid bits are 256 flip-flops.

## Caveats

- `MEM_WAIT` is a flat per-access latency. A real SDRAM controller has row
  hits and misses, refresh, and usually accepts writes into a FIFO, so
  stores may be cheaper than modelled here and reads near-row cheaper or
  more expensive. Treat the numbers as an estimate.
- The burst model returns one word every two cycles, slower than a real
  SDRAM burst, so the cached numbers are somewhat pessimistic.
- The cache has only been exercised in Verilator, not synthesised yet.
  `c_ready` on a hit is combinational from the tag RAM output and the tag
  compare into PicoRV32, which is the most likely critical path at 50 MHz.
  `doom_core` invalidates it whenever the CPU is stopped; a future DMA
  engine writing SDRAM while the CPU runs would have to invalidate it too.
- The cycle counts include more game tics per frame when the CPU is slower,
  since DOOM catches up on elapsed time before drawing.
