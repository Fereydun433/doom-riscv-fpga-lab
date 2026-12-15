# Board I/O blocks (board-agnostic)

Synthesizable SystemVerilog blocks for running the DOOM SoC (`rtl/doom_soc.sv`)
on a real FPGA board. Nothing here uses vendor primitives; once the board is
known, only a thin top-level and a constraints file (XDC / QSF) are needed.

Run the tests from the repository root:

```sh
make -f rtl/board/board.mk sim-board    # verilator -Wall lint + all testbenches
make -f rtl/board/board.mk sim-sdram    # SDRAM controller testbench only
make -f rtl/board/board.mk lint-board   # lint only
```

## Blocks

| File | Clock | Purpose |
|------|-------|---------|
| `vga_scanout.sv` | pixel | 640x480@60 timing, 320x200 framebuffer scaled 2x, 640x400 letterboxed (40 black lines top/bottom) |
| `fb_dualport.sv` | sys write / pixel read | Inferable simple dual-port, dual-clock RAM, registered read (1-cycle latency) |
| `xrgb_pack.sv` | comb. | 32-bit `0x00RRGGBB` (what doomgeneric writes) to RGB332 / 444 / 565 / 888 |
| `ps2_rx.sv` | sys | PS/2 receiver: 2-FF sync, glitch filter, odd-parity check, stall timeout |
| `ps2_doom_keys.sv` | sys | Scancode set 2 (E0 / F0 / E1 handled) to `doomkeys.h` codes |
| `ps2_keyboard.sv` | sys | `ps2_rx` + `ps2_doom_keys`; outputs go straight to `doom_soc` |
| `uart_tx.sv` | sys | 8N1 transmitter (default 115200) with 256-byte FIFO, for the console |
| `sdram_ctrl.sv` | sys (50 MHz) | DE1-SoC 64 MB SDR SDRAM controller, 32-bit PicoRV32-style bus (see below) |

### Ports

```
vga_scanout #(PIX_W=8, BPC=4, FB_W=320, FB_H=200, <VESA timing params>, SYNC_ACTIVE_HIGH=0)
  in  pix_clk, rst
  out fb_addr[15:0]          -> fb_dualport.rd_addr
  in  fb_data[PIX_W-1:0]     <- fb_dualport.rd_data (one pix_clk later)
  out vga_r/g/b[BPC-1:0], vga_hs, vga_vs, de, pix_x[9:0], pix_y[9:0], vblank, frame_start

fb_dualport #(PIX_W=8, DEPTH=64000)
  in  wr_clk, wr_en, wr_addr[15:0], wr_data[PIX_W-1:0]
  in  rd_clk, rd_addr[15:0]   out rd_data[PIX_W-1:0]

xrgb_pack #(PIX_W=8)          in xrgb[31:0]   out pix[PIX_W-1:0]

ps2_keyboard #(CLK_HZ=50_000_000)
  in  clk, rst, ps2_clk, ps2_data
  out key_push, key_event[8:0] = {pressed, doomkey[7:0]}   -> doom_soc.key_push / key_event
  out last_code[7:0], frame_error                           (debug, e.g. LEDs)

uart_tx #(CLK_HZ=50_000_000, BAUD=115200, FIFO_DEPTH=256)
  in  clk, rst, in_valid, in_data[7:0]    <- doom_soc.console_valid / console_data
  out tx, full, overflow (sticky), busy
```

PIX_W: 8 = RGB332, 12 = RGB444, 16 = RGB565, 24 = RGB888. BPC is the DAC width
of the board (4 for Basys 3 / Nexys A7 / DE10-Lite / Pmod VGA, 8 for DE1-SoC).
`rst` is synchronous and active high everywhere.

Key map: arrows (also keypad arrows), Ctrl = fire, Space = use, Shift = run,
Alt = strafe, `,` `.` = strafe left/right, Enter, Esc, Tab (map), Backspace,
y / n, 1..7 (weapons), `-` `=`. Other keys are dropped.

## Framebuffer size and BRAM

320 x 200 = 64000 pixels. `doom_soc` keeps 32 bits per pixel (256 000 bytes),
which does not fit most boards. Store fewer bits per pixel:

| PIX_W | bits | Xilinx RAMB36 | Intel M9K (MAX 10) | Intel M10K (Cyclone V) |
|-------|------|---------------|--------------------|------------------------|
| 8 (RGB332 or palette index) | 512 000 | 16 | 64 | ~64 |
| 12 (RGB444) | 768 000 | 24 | 96 | ~96 |
| 16 (RGB565) | 1 024 000 | 32 | 128 | ~128 |
| 24 (RGB888) | 1 536 000 | 48 | 192 (does not fit 10M50) | ~192 |
| 32 (as in doom_soc) | 2 048 000 | 64 | does not fit | ~256 |

Available: XC7A35T (Arty A7-35, Basys 3) 50 RAMB36; XC7A100T (Nexys A7-100T,
Arty A7-100) 135; MAX 10 10M50 (DE10-Lite) 182 M9K; Cyclone V 5CSEMA5
(DE1-SoC) 397 M10K.

Recommendation: **PIX_W = 8**. RGB332 works today with `xrgb_pack`. For exact
colours, a later step can write DOOM's 8-bit palette index instead of XRGB
and add a 256-entry palette lookup between `fb_dualport` and the DAC (same
BRAM cost).

Other estimates (7-series LUT/FF, approximate): `vga_scanout` ~80/70,
`ps2_keyboard` ~90/70, `uart_tx` ~50/40 + 1 RAMB18 (or M9K) for the FIFO.
PicoRV32 RV32IM is ~2-3k LUTs.

## Feeding the framebuffer without touching doom_soc

`doom_soc` exposes its memory bus. A board top can snoop CPU writes to
`0x2000_0000 .. 0x2003_E7FF`:

```systemverilog
wire fb_we = mem_valid && mem_ready && mem_wstrb == 4'hF &&
             mem_addr >= 32'h2000_0000 && mem_addr < 32'h2003_E800;
xrgb_pack #(.PIX_W(8)) u_pack (.xrgb(mem_wdata), .pix(fb_pix));
fb_dualport #(.PIX_W(8)) u_fb (.wr_clk(sys_clk), .wr_en(fb_we),
    .wr_addr(mem_addr[17:2]), .wr_data(fb_pix),
    .rd_clk(pix_clk), .rd_addr(fb_addr), .rd_data(fb_data));
```

## What the board top-level must add

1. **Clocks**: MMCM (Xilinx Clocking Wizard) or PLL (Intel IP) making the
   system clock (e.g. 50 MHz) and the pixel clock (25.175 MHz, or 25.000 MHz
   which monitors accept). Arty / Nexys / Basys: 100 MHz input. DE10-Lite /
   DE1-SoC: 50 MHz input. Use the PLL `locked` signal in the reset.
2. **Reset**: button + PLL locked, synchronised separately into each clock
   domain (sys reset -> `resetn` of doom_soc and `rst` of ps2/uart; pixel
   reset -> `vga_scanout`).
3. **External RAM for the 16 MiB**: `doom_soc` models RAM as an array; on
   hardware it must become a bus to an external memory controller:
   - Arty A7 (DDR3) / Nexys A7 (DDR2): LiteDRAM (LiteX) or Xilinx MIG, with a
     small cache or wait-state handshake on `mem_ready`.
   - DE10-Lite / DE1-SoC (64 MB SDRAM): `sdram_ctrl.sv` (below), or the
     Altera/Intel SDRAM controller (Platform Designer).
   - Basys 3 has **no external RAM** (only 225 KB BRAM): DOOM cannot run there;
     only the VGA / keyboard / UART demo can.
4. **WAD / disk**: the simulator's `disk_*` ports need a real source: SD card
   (Pmod SD / on-board microSD), SPI flash, or preloading the WAD into DRAM
   over UART/JTAG.
5. **Pins and I/O standards** (XDC / QSF). PS/2 lines need pull-ups (on-board
   or `PULLUP true`). Board notes:
   - Basys 3, Nexys A7: on-board VGA (4:4:4) and USB-HID host that speaks PS/2
     (plug a USB keyboard into the USB-HID port), USB-UART.
   - Arty A7: no VGA, no PS/2: needs Pmod VGA and Pmod PS2. USB-UART on board.
   - DE10-Lite: VGA (4:4:4) on board; no PS/2 and no USB-UART: use a PS/2 or
     USB-serial adapter on the GPIO/Arduino header, or JTAG UART.
   - DE1-SoC: VGA (8:8:8 ADV7123, also needs `VGA_CLK`, `VGA_BLANK_N` = `de`,
     `VGA_SYNC_N` = 0), PS/2 port; the UART belongs to the HPS, so use GPIO or
     JTAG UART for the console.
6. **Console rate**: 115200 baud is ~11.5 kB/s. If losing console bytes
   matters, stall the CPU while `uart_tx.full` is high (hold `mem_ready` low
   for console writes); otherwise check the sticky `overflow` flag.

## SDRAM controller (`sdram_ctrl.sv`, DE1-SoC)

Target: the FPGA-side SDRAM of the DE1-SoC, one IS42S16320D/F (-7):
64 MB = 4 banks x 8192 rows x 1024 columns x 16 bit, 8192 refreshes / 64 ms,
3.3-V LVTTL. Clock: CLOCK_50 (`CLK_HZ = 50_000_000`), CAS latency 2.

### Interface

```
sdram_ctrl #(CLK_HZ = 50_000_000, CAS_LATENCY = 2)   // CL 3 also supported
  in  clk, rst_n                       // rst_n: async assert; release synchronously
  in  valid, addr[25:2], wdata[31:0], wstrb[3:0]     // hold while valid && !ready
  out ready                            // 1-cycle pulse
  out rdata[31:0]                      // valid in the ready cycle of a read
  out init_done                        // power-up sequence finished (~200.5 us)
  out sdram_a[12:0], sdram_ba[1:0], sdram_cs_n, sdram_ras_n, sdram_cas_n,
      sdram_we_n, sdram_cke, sdram_dqm[1:0] /*{UDQM,LDQM}*/,
      sdram_dq_o[15:0], sdram_dq_oe
  in  sdram_dq_i[15:0]
```

Top level:

```systemverilog
assign DRAM_DQ   = sdram_dq_oe ? sdram_dq_o : 16'bz;
assign DRAM_UDQM = sdram_dqm[1];
assign DRAM_LDQM = sdram_dqm[0];
// DRAM_CLK: inverted clk, see "Clock phase" below
```

- Address mapping: `addr[25:13]` = row, `addr[12:11]` = bank,
  `addr[10:2]` = column word (column = `{addr[10:2], 1'b0}`).
- Each 32-bit word is one BL=2 sequential burst: `wdata[15:0]` / `rdata[15:0]`
  at the even column, `[31:16]` at the odd one (little-endian). Byte writes
  use DQM (`wstrb` bit set = byte written), no read-modify-write.
- Closed-page policy: ACT, then READ/WRITE with auto-precharge, every time.
  All banks are idle between accesses.
- Writes are posted: `ready` comes in the cycle after ACT; data and strobes
  are latched and the burst finishes on its own. A read that follows still
  sees the new data (the controller serialises commands).
- Auto-refresh every 374 cycles (7.48 us; limit 7.8125 us). A pending refresh
  wins over a new request in IDLE; an access holds the controller for at most
  ~6 cycles, so refresh is never starved and never delayed by more than that.
- Power-up: 200 us of COMMAND INHIBIT with CKE and DQM high, PRECHARGE ALL,
  8 AUTO REFRESH, LOAD MODE (BL 2, sequential, CL, burst write), then
  `init_done`. Requests made before `init_done` simply wait.
- Timing in cycles is derived from `CLK_HZ` (rounded up): at 50 MHz
  tRCD/tRP/tWR = 1, tRAS = 2, tRC/tRFC = 3, tMRD = 2.

### Latency (50 MHz, CL 2, from `sim-sdram`)

Cycles with `valid` high, counting the edge at which the CPU samples `ready`
(the PicoRV32 bus-cycle count; 2 = the fastest possible handshake):

| Access | min | average (random traffic) | max |
|--------|-----|--------------------------|-----|
| read   | 6   | 6.3  | 11 |
| write  | 2   | 3.0 (3.6 back-to-back) | 7 |

Read: ACT (edge k), READ (k+1), data in the DQ input register at k+3 and
k+4, `ready` cycle after k+4, CPU samples at k+5. The maximum includes a
refresh and a preceding posted write. With CL 3 a read takes one more cycle.
Peak bandwidth is therefore roughly 4 B / 6 cycles = 33 MB/s for reads.
`doom_core` puts an 8 KiB cache (`rtl/cache.sv`) in front of the
controller; with it DOOM runs E1M1 at about 1.9 fps at 50 MHz in the
`sim-de1soc-doom` simulation (`docs/BOARD_FIRMWARE.md`).

### Clock phase and DQ sampling

Assumption: **SDRAM CLK = inverted `clk`** (180 degrees). All SDRAM outputs
are registers clocked on the rising edge of `clk` with nothing after them, so
they can go into the I/O cells; the SDRAM samples them on its rising edge,
i.e. the falling edge of `clk`, half a period (10 ns) later. Setup margin
is 10 ns - tCO - board vs. tDS 1.5 ns; hold margin is tCO + board vs. tDH 0.8 ns.

Reads: a READ registered at rising edge r is taken by the SDRAM at r + 0.5.
With CL 2 word 0 is driven from edge (r+1.5) + tAC (5.4 ns max) until edge
(r+2.5) + tOH (2.5 ns min), and the DQ input register samples it at rising
edge **r + CL** (word 1 at r + CL + 1). At 50 MHz that leaves about 4.6 ns
of setup (minus board/input delay) and 12.5 ns of hold. The controller does
not drive DQ before edge r + CL + 2 (SDRAM is Hi-Z by r + CL + 1.5 + tHZ),
so there is no bus contention on read-to-write turnaround.

Generating DRAM_CLK on the board:

- Simplest: a second PLL output at 50 MHz with -180 degrees (or `~clk` through
  an ALTDDIO_OUT / DDIO output with `datain_h = 0`, `datain_l = 1`, which
  keeps the clock-to-pin delay equal to the data pins). Avoid plain
  `assign DRAM_CLK = ~clk;` through general routing: it works at 50 MHz but
  its delay is unconstrained.
- If timing analysis shows little read setup slack, shift DRAM_CLK a few ns
  earlier (e.g. PLL phase -150 instead of -180 degrees); this moves read
  data earlier and shortens output setup, which has plenty of slack.

QSF (pin numbers from the DE1-SoC manual, all `3.3-V LVTTL`):

```
DRAM_ADDR[0..12]: AK14 AH14 AG15 AE14 AB15 AC14 AD14 AF15 AH15 AG13 AG12 AH13 AJ14
DRAM_BA[0..1]:    AF13 AJ12
DRAM_DQ[0..15]:   AK6 AJ7 AK7 AK8 AK9 AG10 AK11 AJ11 AH10 AJ10 AJ9 AH9 AH8 AH7 AJ6 AJ5
DRAM_LDQM AB13  DRAM_UDQM AK12  DRAM_RAS_N AE13  DRAM_CAS_N AF11
DRAM_CKE AK13   DRAM_CLK AH12   DRAM_WE_N AA13   DRAM_CS_N AG11

set_instance_assignment -name FAST_OUTPUT_REGISTER ON -to DRAM_ADDR[*]
set_instance_assignment -name FAST_OUTPUT_REGISTER ON -to DRAM_BA[*]
set_instance_assignment -name FAST_OUTPUT_REGISTER ON -to DRAM_*QM
set_instance_assignment -name FAST_OUTPUT_REGISTER ON -to DRAM_*_N
set_instance_assignment -name FAST_OUTPUT_REGISTER ON -to DRAM_DQ[*]
set_instance_assignment -name FAST_OUTPUT_ENABLE_REGISTER ON -to DRAM_DQ[*]
set_instance_assignment -name FAST_INPUT_REGISTER ON -to DRAM_DQ[*]
```

(`sdram_dq_oe` is one register; Quartus duplicates it into every DQ output
enable register when FAST_OUTPUT_ENABLE_REGISTER is set.)

SDC suggestion (datasheet -7 values; add ~0.5-1 ns of board delay):

```tcl
create_clock -name clk50 -period 20.000 [get_ports CLOCK_50]
derive_pll_clocks
derive_clock_uncertainty
# Clock as seen at the SDRAM pin. With a PLL use its output clock as -source.
create_generated_clock -name sdram_clk -source [get_ports CLOCK_50] -invert \
    [get_ports DRAM_CLK]
set sdram_out [get_ports {DRAM_ADDR[*] DRAM_BA[*] DRAM_*QM DRAM_RAS_N DRAM_CAS_N DRAM_WE_N DRAM_CS_N DRAM_CKE DRAM_DQ[*]}]
set_output_delay -clock sdram_clk -max  1.5 $sdram_out   ;# tDS / tAS
set_output_delay -clock sdram_clk -min -0.8 $sdram_out   ;# tDH / tAH
set_input_delay  -clock sdram_clk -max  5.4 [get_ports DRAM_DQ[*]]   ;# tAC (CL2)
set_input_delay  -clock sdram_clk -min  2.5 [get_ports DRAM_DQ[*]]   ;# tOH
```

The default setup relationships are the intended ones (outputs: rising clk to
the next SDRAM edge, 10 ns; inputs: SDRAM edge to the next rising clk, 10 ns),
so no multicycle exceptions are needed.

### Verification (`make -f rtl/board/board.mk sim-sdram`)

`sim/board/sdram_model.h` is a cycle-accurate C++ model of the chip (data
storage plus command-timing checks: power-up wait, init order, mode register
fields and CL vs. tCK, tRCD, tRP, tRC, tRAS, tWR/tDAL, tRRD, tRFC, tMRD,
commands to idle/active banks, burst interruption, DQ contention, max
7.8125 us between REFs, 64 ms row retention). `sim/board/tb_sdram.cpp` drives
the controller like PicoRV32 and checks data byte-by-byte against a reference:
address-bit aliasing, all 15 byte-strobe patterns, first/last words of rows
in all banks, 300k random accesses (random, hot-set and row-boundary
addresses; random strobes; back-to-back and long gaps), 70 ms of idle
refresh, then read-back of every written word (~22 M cycles, ~7 s).

## Limitations

- The testbenches check logic and timing in simulation only; no synthesis or
  timing closure has been run for a real device.
- `fb_dualport` ignores partial (byte) writes in the snoop example above; it
  assumes doomgeneric writes whole 32-bit pixels.
- PS/2 is receive-only: keyboard LEDs and typematic settings are not set
  (keyboards work with their power-on defaults).
- `sdram_ctrl` has been verified only against the behavioral model; DQ
  capture margins depend on the DRAM_CLK phase and board delays and must be
  checked with TimeQuest (and on the board) once the top level exists.
