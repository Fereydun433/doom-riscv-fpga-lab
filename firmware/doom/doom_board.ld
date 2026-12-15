/*
 * DOOM firmware layout for the DE1-SoC board (64 MiB SDRAM at 0).
 *
 *   0x00000000  2 MiB   code and read-only data (firmware loaded at 0)
 *   0x00200000  30 MiB  data, bss, heap, stack (stack at the top)
 *   0x02000000  32 MiB  WAD image written by the JTAG loader (soc.h)
 *
 * Everything the program owns stays below 0x02000000. See doom_sim.ld for
 * why the symbols are assigned here and not with --defsym.
 */
__flash      = 0x00000000;
__flash_size = 0x00200000;
__ram        = 0x00200000;
__ram_size   = 0x01E00000;
__stack_size = 0x00100000;   /* 1 MiB */

INCLUDE picolibc.ld

ASSERT(__stack <= 0x02000000, "firmware overlaps the WAD image at 0x02000000")
