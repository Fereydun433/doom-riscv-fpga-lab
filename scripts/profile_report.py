"""Summarise a +profile= sample file by function using the firmware ELF.

Usage: python3 scripts/profile_report.py build/doom/doom.elf build/doom/profile.txt
"""
import bisect
import subprocess
import sys

elf, samples_path = sys.argv[1], sys.argv[2]
nm = subprocess.run(
    ["riscv64-unknown-elf-nm", "-n", "--defined-only", elf],
    capture_output=True, text=True, check=True,
).stdout
symbols = []
for line in nm.splitlines():
    parts = line.split()
    if len(parts) == 3 and parts[1] in "tTwW":
        symbols.append((int(parts[0], 16), parts[2]))
symbols.sort()
addrs = [a for a, _ in symbols]

totals = {}
total = 0
for line in open(samples_path):
    addr, count = line.split()
    addr, count = int(addr, 16), int(count)
    i = bisect.bisect_right(addrs, addr) - 1
    name = symbols[i][1] if i >= 0 else "?"
    totals[name] = totals.get(name, 0) + count
    total += count

for name, count in sorted(totals.items(), key=lambda x: -x[1])[:25]:
    print(f"{100.0 * count / total:6.2f}%  {name}")
