// DoomGeneric platform layer for the simulated PicoRV32 DOOM SoC.
#include <stdint.h>
#include <stdio.h>

#include "doomgeneric.h"
#include "soc.h"

void DG_Init(void)
{
    printf("DG_Init: %ux%u framebuffer at 0x20000000\n",
           DOOMGENERIC_RESX, DOOMGENERIC_RESY);
}

void DG_DrawFrame(void)
{
    volatile uint32_t *fb = SOC_FRAMEBUFFER;
    const uint32_t *src = (const uint32_t *)DG_ScreenBuffer;
    for (unsigned i = 0; i < DOOMGENERIC_RESX * DOOMGENERIC_RESY; i++)
        fb[i] = src[i];
    SOC_FRAME = 1;
}

uint32_t DG_GetTicksMs(void)
{
    return (uint32_t)(soc_cycles() / (SOC_CLK_HZ / 1000u));
}

void DG_SleepMs(uint32_t ms)
{
    uint64_t end = soc_cycles() + (uint64_t)ms * (SOC_CLK_HZ / 1000u);
    while (soc_cycles() < end)
        ;
}

int DG_GetKey(int *pressed, unsigned char *key)
{
    uint32_t event = SOC_KEY;
    if (!(event & 0x80000000u))
        return 0;
    *pressed = (event >> 8) & 1u;
    *key = (unsigned char)(event & 0xffu);
    return 1;
}

void DG_SetWindowTitle(const char *title)
{
    (void)title;
}

int main(void)
{
    static char *argv[] = { "doom", "-iwad", "freedoom1.wad", NULL };

    printf("DOOM on PicoRV32: starting\n");
    doomgeneric_Create(3, argv);

    for (;;)
        doomgeneric_Tick();
}
