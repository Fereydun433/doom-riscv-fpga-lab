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

## Caveats

- `MEM_WAIT` is a flat per-access latency. A real SDRAM controller has row
  hits and misses, refresh, and usually accepts writes into a FIFO, so
  stores may be cheaper than modelled here and reads near-row cheaper or
  more expensive. Treat the numbers as an estimate.
- The burst model returns one word every two cycles, slower than a real
  SDRAM burst, so the cached numbers are somewhat pessimistic.
- The cache has only been exercised in Verilator, not synthesised. On the
  board, anything else that writes SDRAM while the CPU runs (a DMA engine,
  the JTAG loader) must invalidate it.
- The cycle counts include more game tics per frame when the CPU is slower,
  since DOOM catches up on elapsed time before drawing.
