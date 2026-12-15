// WAD file backend for the DOOM SoC.
//
// Replaces DoomGeneric's w_file_stdc.c.
//
// Simulation build: each lump read becomes a single block-read request on
// the disk device, which copies the bytes straight into the destination
// buffer. Going through stdio instead copies every byte through a small
// FILE buffer, which made start-up several times slower in simulation.
//
// Board build (-DSOC_MEMDISK): the WAD sits in SDRAM (see soc.h). If every
// lump starts on a 4-byte boundary, the file is reported as memory-mapped
// (wad_file_t.mapped), so W_CacheLumpNum returns pointers straight into
// the image instead of copying each lump into the zone heap. This is the
// same path Chocolate Doom uses for mmap'ed WADs. The alignment check
// matters because PicoRV32 traps on misaligned loads and DOOM casts lump
// data to short/int structures. Otherwise reads fall back to memcpy.
#include <stdio.h>
#include <string.h>

#include "soc.h"
#include "w_file.h"
#include "z_zone.h"

extern wad_file_class_t stdc_wad_file;

#ifdef SOC_MEMDISK
static uint32_t read_le32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

// True if the image holds a WAD whose directory and lumps are all in
// range and 4-byte aligned, so lump pointers can be handed out directly.
static int memdisk_mappable(const uint8_t *data, uint32_t size)
{
    if (size < 12 || (memcmp(data, "IWAD", 4) != 0 &&
                      memcmp(data, "PWAD", 4) != 0))
        return 0;
    uint32_t numlumps = read_le32(data + 4);
    uint32_t dir = read_le32(data + 8);
    if (dir > size || numlumps > (size - dir) / 16)
        return 0;
    for (uint32_t i = 0; i < numlumps; i++) {
        const uint8_t *entry = data + dir + 16 * i;
        uint32_t pos = read_le32(entry);
        uint32_t len = read_le32(entry + 4);
        if (len == 0)
            continue;
        if ((pos & 3u) != 0 || pos > size || len > size - pos)
            return 0;
    }
    return 1;
}
#endif

static wad_file_t *W_RvSoc_OpenFile(char *path)
{
    size_t n = strlen(path);
    uint32_t size = soc_disk_size();
    if (n < 4 || size == 0)
        return NULL;
    const char *ext = path + n - 4;
    if (ext[0] != '.' || (ext[1] | 0x20) != 'w' ||
        (ext[2] | 0x20) != 'a' || (ext[3] | 0x20) != 'd')
        return NULL;

    wad_file_t *wad = Z_Malloc(sizeof *wad, PU_STATIC, 0);
    wad->file_class = &stdc_wad_file;
    wad->mapped = NULL;
    wad->length = size;
#ifdef SOC_MEMDISK
    if (memdisk_mappable(SOC_MEMDISK_DATA, size)) {
        wad->mapped = (byte *)SOC_MEMDISK_DATA;
        printf("memdisk: %s mapped at 0x%08x (%u bytes, zero-copy)\n",
               path, (unsigned)(uintptr_t)SOC_MEMDISK_DATA, (unsigned)size);
    }
    else {
        printf("memdisk: %s has unaligned lumps, using copies\n", path);
    }
#endif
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

    soc_disk_read(offset, buffer, (uint32_t)buffer_len);
    return buffer_len;
}

wad_file_class_t stdc_wad_file = {
    W_RvSoc_OpenFile,
    W_RvSoc_CloseFile,
    W_RvSoc_Read,
};
