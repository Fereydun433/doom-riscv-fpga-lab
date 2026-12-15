// WAD file backend for the DOOM SoC.
//
// Replaces DoomGeneric's w_file_stdc.c. Each lump read becomes a single
// block-read request on the disk device, which copies the bytes straight
// into the destination buffer. Going through stdio instead copies every
// byte through a small FILE buffer, which made start-up several times
// slower in simulation.
#include <string.h>

#include "soc.h"
#include "w_file.h"
#include "z_zone.h"

extern wad_file_class_t stdc_wad_file;

static wad_file_t *W_RvSoc_OpenFile(char *path)
{
    size_t n = strlen(path);
    if (n < 4 || SOC_DISK_SIZE == 0)
        return NULL;
    const char *ext = path + n - 4;
    if (ext[0] != '.' || (ext[1] | 0x20) != 'w' ||
        (ext[2] | 0x20) != 'a' || (ext[3] | 0x20) != 'd')
        return NULL;

    wad_file_t *wad = Z_Malloc(sizeof *wad, PU_STATIC, 0);
    wad->file_class = &stdc_wad_file;
    wad->mapped = NULL;
    wad->length = SOC_DISK_SIZE;
    return wad;
}

static void W_RvSoc_CloseFile(wad_file_t *wad)
{
    Z_Free(wad);
}

static size_t W_RvSoc_Read(wad_file_t *wad, unsigned int offset,
                           void *buffer, size_t buffer_len)
{
    if (offset >= wad->length)
        return 0;
    if (buffer_len > wad->length - offset)
        buffer_len = wad->length - offset;
    if (buffer_len == 0)
        return 0;

    SOC_DISK_OFFSET = offset;
    SOC_DISK_ADDR = (uint32_t)(uintptr_t)buffer;
    SOC_DISK_LEN = (uint32_t)buffer_len;
    SOC_DISK_CMD = 1;
    while (SOC_DISK_CMD != 0)
        ;
    return buffer_len;
}

wad_file_class_t stdc_wad_file = {
    W_RvSoc_OpenFile,
    W_RvSoc_CloseFile,
    W_RvSoc_Read,
};
