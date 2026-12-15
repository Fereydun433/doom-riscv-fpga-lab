"""Convert binary PPM (P6) images to PNG using only the standard library.

Usage:
    python3 scripts/frame_to_png.py                 # build/riscv/framebuffer.ppm
    python3 scripts/frame_to_png.py a.ppm b.ppm ... # each saved beside its PPM
"""
from pathlib import Path
import struct
import sys
import zlib


def read_ppm(path):
    data = path.read_bytes()
    fields = []
    pos = 0
    while len(fields) < 4:
        while data[pos:pos + 1].isspace():
            pos += 1
        if data[pos:pos + 1] == b"#":
            pos = data.index(b"\n", pos) + 1
            continue
        end = pos
        while not data[end:end + 1].isspace():
            end += 1
        fields.append(data[pos:end])
        pos = end
    pos += 1  # single whitespace after maxval

    if fields[0] != b"P6" or fields[3] != b"255":
        raise SystemExit(f"{path}: unsupported PPM header")

    width, height = int(fields[1]), int(fields[2])
    pixels = data[pos:]
    if len(pixels) != width * height * 3:
        raise SystemExit(f"{path}: incomplete pixel data")
    return width, height, pixels


def chunk(kind, data):
    checksum = zlib.crc32(kind + data) & 0xffffffff
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", checksum)


def write_png(path, width, height, pixels):
    stride = width * 3
    rows = b"".join(
        b"\x00" + pixels[y * stride:(y + 1) * stride] for y in range(height)
    )
    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(rows, 9))
    png += chunk(b"IEND", b"")
    path.write_bytes(png)


def main(args):
    sources = [Path(a) for a in args] or [Path("build/riscv/framebuffer.ppm")]
    for source in sources:
        width, height, pixels = read_ppm(source)
        target = source.with_suffix(".png")
        write_png(target, width, height, pixels)
        print(f"Saved {target} ({width} x {height})")


if __name__ == "__main__":
    main(sys.argv[1:])
