// Memory map of rtl/doom_soc.sv.
#ifndef DOOM_SOC_H
#define DOOM_SOC_H

#include <stdint.h>
#include <string.h>

#define SOC_REG(addr) (*(volatile uint32_t *)(addr))

#define SOC_CONSOLE      SOC_REG(0x10000000u)
#define SOC_EXIT         SOC_REG(0x10000004u)
#define SOC_TIMER_LO     SOC_REG(0x10000008u)
#define SOC_TIMER_HI     SOC_REG(0x1000000Cu)
#define SOC_KEY          SOC_REG(0x10000010u)
#define SOC_FRAME        SOC_REG(0x10000014u)
#define SOC_DISK_SIZE    SOC_REG(0x10000020u)
#define SOC_DISK_OFFSET  SOC_REG(0x10000024u)
#define SOC_DISK_ADDR    SOC_REG(0x10000028u)
#define SOC_DISK_LEN     SOC_REG(0x1000002Cu)
#define SOC_DISK_CMD     SOC_REG(0x10000030u)

#define SOC_FRAMEBUFFER  ((volatile uint32_t *)0x20000000u)

#ifndef SOC_CLK_HZ
#define SOC_CLK_HZ 50000000u
#endif

static inline uint64_t soc_cycles(void)
{
    uint32_t lo = SOC_TIMER_LO;   // latches the high word
    uint32_t hi = SOC_TIMER_HI;
    return ((uint64_t)hi << 32) | lo;
}

// WAD storage.
//
// Simulation build: a block-read "disk" device served by the testbench.
// Board build (-DSOC_MEMDISK): the WAD is preloaded into SDRAM by the
// JTAG loader as an image at SOC_MEMDISK_BASE:
//   +0  u32 magic 'WAD0' (0x30444157, little endian)
//   +4  u32 WAD size in bytes
//   +8  8 bytes padding
//   +16 WAD data
#define SOC_MEMDISK_BASE   0x02000000u
#define SOC_MEMDISK_MAGIC  0x30444157u
#define SOC_MEMDISK_DATA   ((const uint8_t *)(SOC_MEMDISK_BASE + 16u))
#define SOC_MEMDISK_MAX    (0x04000000u - (SOC_MEMDISK_BASE + 16u))

#ifdef SOC_MEMDISK

static inline int soc_memdisk_present(void)
{
    return SOC_REG(SOC_MEMDISK_BASE) == SOC_MEMDISK_MAGIC &&
           SOC_REG(SOC_MEMDISK_BASE + 4u) != 0 &&
           SOC_REG(SOC_MEMDISK_BASE + 4u) <= SOC_MEMDISK_MAX;
}

static inline uint32_t soc_disk_size(void)
{
    return soc_memdisk_present() ? SOC_REG(SOC_MEMDISK_BASE + 4u) : 0;
}

// Callers clip offset and len to soc_disk_size().
static inline void soc_disk_read(uint32_t offset, void *buffer, uint32_t len)
{
    memcpy(buffer, SOC_MEMDISK_DATA + offset, len);
}

#else

static inline uint32_t soc_disk_size(void)
{
    return SOC_DISK_SIZE;
}

static inline void soc_disk_read(uint32_t offset, void *buffer, uint32_t len)
{
    SOC_DISK_OFFSET = offset;
    SOC_DISK_ADDR = (uint32_t)(uintptr_t)buffer;
    SOC_DISK_LEN = len;
    SOC_DISK_CMD = 1;
    while (SOC_DISK_CMD != 0)
        ;
}

#endif

#endif
