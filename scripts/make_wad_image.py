#!/usr/bin/env python3
"""Wrap a WAD file in the memdisk image header for the DE1-SoC board.

The board firmware (make doom-fw-board, -DSOC_MEMDISK) expects the WAD in
SDRAM at 0x02000000 in this layout (all little endian):

    +0   u32  magic 0x30444157 ("WAD0")
    +4   u32  WAD size in bytes
    +8   8 bytes of zero padding
    +16  WAD data

The JTAG loader writes the output file verbatim to address 0x02000000.
The same file can be passed to the simulator with +memdisk-wad=PATH.

Usage: make_wad_image.py INPUT.wad OUTPUT.img
"""
import struct
import sys

MAGIC = 0x30444157
BASE = 0x02000000
SDRAM_END = 0x04000000
HEADER_SIZE = 16


def main(argv):
    if len(argv) != 3:
        sys.stderr.write(__doc__.split("\n\n")[-1].strip() + "\n")
        return 2
    src, dst = argv[1], argv[2]
    with open(src, "rb") as f:
        wad = f.read()

    if len(wad) < 12 or wad[:4] not in (b"IWAD", b"PWAD"):
        sys.stderr.write("error: %s is not a WAD file (no IWAD/PWAD tag)\n"
                         % src)
        return 1
    if BASE + HEADER_SIZE + len(wad) > SDRAM_END:
        sys.stderr.write("error: WAD is %d bytes, only %d fit above 0x%08x\n"
                         % (len(wad), SDRAM_END - BASE - HEADER_SIZE, BASE))
        return 1

    numlumps, diroff = struct.unpack_from("<ii", wad, 4)
    unaligned = 0
    for i in range(max(numlumps, 0)):
        at = diroff + 16 * i
        if at + 16 > len(wad):
            sys.stderr.write("error: WAD directory runs past end of file\n")
            return 1
        pos, size = struct.unpack_from("<ii", wad, at)
        if size and pos % 4:
            unaligned += 1

    header = struct.pack("<II8x", MAGIC, len(wad))
    with open(dst, "wb") as f:
        f.write(header)
        f.write(wad)

    print("%s: %d bytes WAD, %d lumps, image %d bytes for 0x%08x..0x%08x"
          % (dst, len(wad), numlumps, len(wad) + HEADER_SIZE, BASE,
             BASE + HEADER_SIZE + len(wad) - 1))
    if unaligned:
        print("note: %d lumps are not 4-byte aligned; the firmware will "
              "copy lumps instead of mapping them" % unaligned)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
