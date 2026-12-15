# DOOM on the Terasic DE1-SoC

Step-by-step guide for running the PicoRV32 DOOM SoC on a Terasic DE1-SoC
(Cyclone V 5CSEMA5F31C6) in the lab. Persian version: [DE1SOC.fa.md](DE1SOC.fa.md).

The design runs from the board's 64 MB SDRAM. There is no SD card: the
firmware and the WAD are copied into SDRAM over the same USB cable that
programs the FPGA (USB-Blaster II, Virtual JTAG), then the CPU starts.

```
PC (Quartus)  --USB-Blaster II-->  FPGA: JTAG loader -> SDRAM (firmware @0, WAD @0x02000000)
                                         PicoRV32 RV32IM 50 MHz
                                         -> VGA 640x480 (320x200 x2), PS/2 keyboard, UART on GPIO_0[0]
```

## 1. What you need

- DE1-SoC board, its 12 V power supply, USB cable to the port labelled
  **USB BLASTER** (not the HPS USB host or UART ports).
- VGA monitor and VGA cable.
- **PS/2 keyboard.** USB keyboards do **not** work on the FPGA's PS/2 port
  (only keyboards sold with a passive USB-to-PS/2 adapter, which speak PS/2
  themselves, might).
- Optional, for console messages: a **3.3 V** USB-UART adapter (FTDI,
  CP2102, CH340 ...) and two jumper wires.
- PC with Quartus Prime Lite (any recent version with Cyclone V support,
  e.g. 18.1-23.1) and the USB-Blaster II driver (normally installed with
  Quartus; otherwise Device Manager -> update driver ->
  `<quartus>\drivers\usb-blaster-ii`).
- A machine with the RISC-V toolchain (Linux, WSL or the repository's
  Docker image) to build the firmware. You can build it at home and bring
  the `.bin` file.
- A WAD: `freedoom1.wad` (Freedoom, ~28 MB) or the shareware `doom1.wad`
  (~4 MB). Maximum size 32 MB.

## 2. Files

| File | Purpose |
|------|---------|
| `rtl/board/de1soc/doom_de1soc.qpf` / `.qsf` / `.sdc` | Quartus project, pins, timing |
| `rtl/board/de1soc/de1soc_top.sv` | Top level (Terasic pin names) |
| `rtl/board/de1soc/jtag_loader.sv` | Virtual JTAG memory loader |
| `rtl/doom_core.sv` | CPU + MMIO core |
| `rtl/cache.sv` | 8 KiB instruction/data cache between CPU and SDRAM |
| `rtl/board/sdram_ctrl.sv` | SDRAM controller (must be present in your checkout) |
| `scripts/de1soc/load.tcl`, `load.bat` | Loads firmware + WAD over JTAG |
| `sim/board/fw/de1soc_hello.c` | Small bring-up test program |

Simulation (no board needed): `make -f rtl/board/board.mk sim-de1soc`
(and `sim-de1soc-sdram` with the real SDRAM controller and SDRAM model).
`make -f rtl/board/board.mk sim-de1soc-doom` runs DOOM itself on this top
level (see `docs/BOARD_FIRMWARE.md`).

## 3. Build the firmware (before the lab)

Bring-up test (prints to the UART, tests SDRAM, draws a test pattern, waits
for a key):

```sh
make -f rtl/board/board.mk build/board/de1soc/de1soc_hello.bin
```

DOOM: build the board firmware, which reads the WAD from SDRAM at
`0x02000000` (header: magic `0x30444157` "WAD0", 32-bit size, 8 bytes
padding, data at `0x02000010`; `load.tcl` writes the header itself):

```sh
make doom-fw-board        # -> build/doom-board/doom.bin
```

Do not use `build/doom/doom.bin` on the board: that simulator build reads the
WAD through the testbench disk, which the board does not have.

Copy the `.bin` files and the WAD to the lab PC (e.g. a USB stick).

## 4. Compile the FPGA design in Quartus

1. Start Quartus Prime Lite. **File -> Open Project** ->
   `rtl/board/de1soc/doom_de1soc.qpf`.
2. **Processing -> Start Compilation** (Ctrl+L). Takes about 5-15 minutes.
3. Check: no errors; in the compilation report, **Timing Analyzer** ->
   "Slow 1100mV 85C Model" -> Setup summary: no negative slack (red) for
   `CLOCK_50`. Warnings about unused pins / `altera_reserved_tck` are normal.
4. Result: `rtl/board/de1soc/output_files/doom_de1soc.sof`.

From a command prompt instead: `cd rtl\board\de1soc` then
`quartus_sh --flow compile doom_de1soc`.

## 5. Program the FPGA (USB-Blaster II)

1. Connect power and the USB Blaster cable, switch the board on.
2. **Tools -> Programmer**. **Hardware Setup...** -> select
   **DE-SoC [USB-1]** -> Close.
3. Click **Auto Detect**. The JTAG chain has two devices: `SOCVHPS` (the ARM
   side) and the FPGA. If asked for the device type, pick **5CSEMA5**.
4. Right-click the **5CSEMA5** device -> **Change File...** ->
   `output_files/doom_de1soc.sof`. Tick **Program/Configure** for that
   device only. Click **Start**. Progress bar 100% (Successful).

Command line alternative:
`quartus_pgm -m jtag -c "DE-SoC [USB-1]" -o "p;output_files\doom_de1soc.sof@2"`
(`@2` = second device in the chain = FPGA).

After programming: **LEDR9 blinks** (1 Hz heartbeat), **LEDR0** (SDRAM ready)
and **LEDR1** (CPU held, waiting for a load) are on.

If programming fails: check the cable is on the USB Blaster port, try
another USB port, and run `jtagconfig` in a command prompt; it must list
`DE-SoC [USB-1]` with two devices. Leave the MSEL DIP switches at their
factory setting.

## 6. Load firmware and WAD

Close Signal Tap if it is open (the Programmer may stay open). In a Command
Prompt in the repository folder:

```bat
scripts\de1soc\load.bat build\board\de1soc\de1soc_hello.bin
scripts\de1soc\load.bat build\doom-board\doom.bin freedoom1.wad
```

or directly `quartus_stp -t scripts/de1soc/load.tcl <firmware.bin> [<file.wad>]`.
Options: `-norun` (do not start the CPU), `-noverify`, `-chunk <KiB>`
(DR scan size, default 8, halved automatically if refused), `-list`
(show cables/devices).

What the script does: checks the loader ID ("JLD1"), holds the CPU in
reset, tests a scan with write + read-back, writes the firmware to `0`, the
WAD header and data to `0x02000000`, checks that the loader counted every
word, reads back samples, then releases the CPU. Typical output:

```
loader: JLD1 found
status: words=0 flags=0x03 (init_done grant)
chunk : 8192 bytes per DR scan (probe write/read-back OK)
  firmware: ...
  WAD:  27.xx / 27.xx MiB  ... KiB/s
status: words=... flags=0x03 (init_done grant)
verify: OK
run   : CPU released (... cpu_running)
```

**Load time (estimate, not yet measured on the board):** the FPGA side
accepts one 32-bit word per 32 TCK cycles (3 MB/s at 24 MHz TCK); in
practice the USB/JTAG server overhead per scan dominates. Expect roughly
0.3-1.5 MB/s, i.e. **~3-15 s for a 4 MB WAD** and **~20-90 s for a 28 MB
WAD**. The script prints the real rate; with `-chunk 16` or `-chunk 32`
it may be faster. While loading, HEX shows the number of words written
and LEDR7 flickers.

The WAD stays in SDRAM until power-off. To restart without loading again:
**KEY0** (reset; the CPU then waits) then **KEY1** (run). To load another
firmware, just run `load.bat` again (no need to reprogram the FPGA).

## 7. Connections

**VGA**: monitor on the VGA connector. 640x480 at 60 Hz (25.0 MHz pixel
clock); the 320x200 image is doubled and has black bars at top and bottom.

**Keyboard**: PS/2 connector. Arrows = move, Ctrl = fire, Space = use/open,
Shift = run, Alt = strafe, `,` `.` = strafe, Enter, Esc (menu), Tab (map),
1-7 = weapons, y/n. Press a key: LEDR8 flashes.

**UART console (optional)**: 115200 baud, 8N1, 3.3 V, on the 40-pin
header labelled **GPIO 0** (JP1):

| JP1 pin | Signal | Connect to adapter |
|---------|--------|--------------------|
| 1 | GPIO_0[0] = UART TX (FPGA output) | **RX** |
| 12 | GND | **GND** |

Pin 1 is marked on the board. Pins 11 (5 V) and 29 (3.3 V) are power
outputs: do **not** connect them. Leave the adapter's TX unconnected and
use a 3.3 V adapter. Open the COM port with PuTTY / TeraTerm / the Arduino
serial monitor at 115200.

The CPU waits when the UART buffer is full, so no console text is lost
(long DOOM startup messages slow the start slightly).

## 8. LEDs and 7-segment display

| LED | Meaning |
|-----|---------|
| LEDR0 | SDRAM initialised |
| LEDR1 | CPU held in reset, JTAG loader owns memory (waiting for / during load) |
| LEDR2 | CPU running |
| LEDR3 | Program exited (wrote the exit register) |
| LEDR4 | ... with a non-zero exit code (error) |
| LEDR5 | CPU trap (illegal instruction / misaligned access) |
| LEDR6 | Bus fault (access to an unmapped address) |
| LEDR7 | JTAG loader activity |
| LEDR8 | PS/2 key received |
| LEDR9 | Heartbeat, 1 Hz (FPGA configured, clock running) |

HEX5..HEX0 show, first match wins:

1. SW0 up: HEX5-4 = last PS/2 scancode, HEX3-0 = frame counter
2. bus fault: the faulting address (low 24 bits)
3. exited: the exit code (low 24 bits)
4. CPU held: words written by the loader
5. running: HEX5-4 = last PS/2 scancode, HEX3-0 = frames presented (hex)

Buttons: **KEY0** = reset (memory content is kept; CPU waits),
**KEY1** = start the CPU from what is in SDRAM.

## 9. Troubleshooting

| Symptom | Likely cause / what to do |
|---------|---------------------------|
| LEDR9 not blinking | FPGA not programmed (or wrong `.sof`). Program again. |
| LEDR0 off | SDRAM controller did not finish initialisation. Press KEY0; reprogram. |
| `load.tcl`: no JTAG cable | USB cable on the wrong port or driver missing; `jtagconfig` must list `DE-SoC [USB-1]`. |
| `load.tcl`: cannot lock device | Close Signal Tap / other JTAG tools, retry. |
| `load.tcl`: loader ID wrong | `.sof` not loaded (power was cycled?) or programming failed. Reprogram. |
| `load.tcl`: word count / overflow error | TCK too fast for the design: `jtagconfig --setparam 1 JtagClock 16M` (or 6M), then retry. |
| `load.tcl`: verify mismatch | SDRAM problem: reprogram, retry; if repeatable, report the addresses. |
| LEDR5 (trap) right after start | Wrong file (ELF instead of `.bin`, or simulator build), or load corrupted: reload. |
| LEDR6 (bus fault) | HEX shows the address. 0x10000020-30 area = firmware expects the simulator's disk interface: use the board firmware build. |
| LEDR3+LEDR4 | Program exited with an error; HEX = exit code; check the UART console. |
| LEDR2 on, HEX frame counter running, no picture | Monitor input / cable; try another monitor (must accept 640x480@60). |
| Picture but keys do nothing, LEDR8 never flashes | USB keyboard (not supported) or bad PS/2 keyboard; try another PS/2 keyboard. |
| UART garbage / nothing | 115200 8N1; adapter RX to JP1 pin 1; GND connected; correct COM port. |
| Very slow game | About 1.9 fps in E1M1 is expected (PicoRV32 at 50 MHz, 8 KiB cache, SDRAM). Much slower: check that the `.sof` is from a build with `rtl/cache.sv`. |

## 10. What has and has not been verified

Verified in simulation (Verilator, no warnings with `-Wall`):
the whole top level with the JTAG load protocol (the exact scans that
`load.tcl` produces, through a `quartus_stp` mock), firmware run, UART
output with back-pressure, PS/2 key, and pixel-exact VGA output; also
with the real `sdram_ctrl.sv` against a timing-checking SDRAM model.
DOOM (Freedoom, `sim/keys/new_game.txt`) runs on the same top level with
the cache, the real SDRAM controller and the SDRAM model up to E1M1
in-game frames, captured from the VGA pins (`sim-de1soc-doom`).

Not verified yet (needs Quartus / the board): synthesis and fitting in
Quartus, timing closure at 50 MHz, the `sld_virtual_jtag` and `altddio_out`
instantiations, `load.tcl` against the real `quartus_stp` (DR length limit,
hex string handling, load speed), SDRAM I/O timing on the board, and
VGA/PS/2/UART on real hardware.
