/*
 * DOOM firmware layout for the simulated SoC with 16 MiB RAM.
 *
 * Code and read-only data in the first 2 MiB, RAM (data, bss, heap,
 * stack) in the remaining 14 MiB. The stack sits at the top of RAM.
 *
 * The symbols are set here rather than with -Wl,--defsym: picolibc.ld
 * sizes the heap and stack with DEFINED(__stack_size), and ld only treats
 * a symbol as defined if it is assigned earlier in the script. Command
 * line --defsym assignments are placed after the script, so the stack
 * size silently fell back to picolibc's 4 KiB default.
 */
__flash      = 0x00000000;
__flash_size = 0x00200000;
__ram        = 0x00200000;
__ram_size   = 0x00E00000;
__stack_size = 0x00040000;   /* 256 KiB */

INCLUDE picolibc.ld
