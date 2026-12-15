# Board I/O blocks (board-agnostic)

Synthesizable SystemVerilog blocks for running the DOOM SoC (`rtl/doom_soc.sv`)
on a real FPGA board. Nothing here uses vendor primitives; once the board is
known, only a thin top-level and a constraints file (XDC / QSF) are needed.

Run the tests from the repository root:

```sh
make -f rtl/board/board.mk sim-board    # verilator -Wall lint + 4 testbenches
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
   - DE10-Lite / DE1-SoC (64 MB SDRAM): Altera/Intel SDRAM controller (Platform
     Designer) or a simple custom SDR controller.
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

## Limitations

- The testbenches check logic and timing in simulation only; no synthesis or
  timing closure has been run for a real device.
- `fb_dualport` ignores partial (byte) writes in the snoop example above; it
  assumes doomgeneric writes whole 32-bit pixels.
- PS/2 is receive-only: keyboard LEDs and typematic settings are not set
  (keyboards work with their power-on defaults).
