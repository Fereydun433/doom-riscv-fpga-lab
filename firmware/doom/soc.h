// Memory map of rtl/doom_soc.sv.
#ifndef DOOM_SOC_H
#define DOOM_SOC_H

#include <stdint.h>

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

#endif
