// Word-at-a-time memset and memcpy.
//
// The picolibc build in the toolchain uses byte loops, which dominated
// DOOM start-up (zone and screen clearing). These versions replace the
// library symbols at link time. This file is compiled with
// -fno-tree-loop-distribute-patterns so GCC does not turn the loops
// back into calls to memset/memcpy.
#include <stddef.h>
#include <stdint.h>

void *memset(void *dest, int value, size_t n)
{
    uint8_t *d = dest;
    uint8_t byte = (uint8_t)value;

    while (n != 0 && ((uintptr_t)d & 3u) != 0) {
        *d++ = byte;
        n--;
    }

    uint32_t word = byte * 0x01010101u;
    uint32_t *w = (uint32_t *)d;
    while (n >= 16) {
        w[0] = word;
        w[1] = word;
        w[2] = word;
        w[3] = word;
        w += 4;
        n -= 16;
    }
    while (n >= 4) {
        *w++ = word;
        n -= 4;
    }

    d = (uint8_t *)w;
    while (n != 0) {
        *d++ = byte;
        n--;
    }
    return dest;
}

void *memcpy(void *restrict dest, const void *restrict src, size_t n)
{
    uint8_t *d = dest;
    const uint8_t *s = src;

    if ((((uintptr_t)d ^ (uintptr_t)s) & 3u) == 0) {
        while (n != 0 && ((uintptr_t)d & 3u) != 0) {
            *d++ = *s++;
            n--;
        }
        uint32_t *wd = (uint32_t *)d;
        const uint32_t *ws = (const uint32_t *)s;
        while (n >= 16) {
            wd[0] = ws[0];
            wd[1] = ws[1];
            wd[2] = ws[2];
            wd[3] = ws[3];
            wd += 4;
            ws += 4;
            n -= 16;
        }
        while (n >= 4) {
            *wd++ = *ws++;
            n -= 4;
        }
        d = (uint8_t *)wd;
        s = (const uint8_t *)ws;
    }

    while (n != 0) {
        *d++ = *s++;
        n--;
    }
    return dest;
}
