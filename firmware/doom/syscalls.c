// Minimal POSIX layer for picolibc on the DOOM SoC.
//
// The console is stdout/stderr. Any path ending in ".wad" opens the
// block-read disk device, which holds a single WAD image. Every other
// file is reported as missing, so configuration and save games are
// simply skipped.
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/types.h>
#include <unistd.h>

#include "soc.h"

static int console_putc(char c, FILE *file)
{
    (void)file;
    SOC_CONSOLE = (unsigned char)c;
    return (unsigned char)c;
}

static FILE console_file =
    FDEV_SETUP_STREAM(console_putc, NULL, NULL, _FDEV_SETUP_WRITE);

FILE *const stdin = NULL;
FILE *const stdout = &console_file;
FILE *const stderr = &console_file;

void _exit(int status)
{
    SOC_EXIT = (uint32_t)status;
    for (;;)
        ;
}

#define DISK_FD 3

static int disk_open;
static off_t disk_pos;

static int is_wad(const char *path)
{
    size_t n = strlen(path);
    if (n < 4)
        return 0;
    const char *ext = path + n - 4;
    return ext[0] == '.' &&
           (ext[1] | 0x20) == 'w' &&
           (ext[2] | 0x20) == 'a' &&
           (ext[3] | 0x20) == 'd';
}

int open(const char *path, int flags, ...)
{
    if (is_wad(path) && (flags & 3) == 0 /* O_RDONLY */ &&
        SOC_DISK_SIZE != 0 && !disk_open) {
        disk_open = 1;
        disk_pos = 0;
        return DISK_FD;
    }
    errno = ENOENT;
    return -1;
}

int close(int fd)
{
    if (fd == DISK_FD && disk_open) {
        disk_open = 0;
        return 0;
    }
    errno = EBADF;
    return -1;
}

ssize_t read(int fd, void *buf, size_t count)
{
    if (fd != DISK_FD || !disk_open) {
        errno = EBADF;
        return -1;
    }
    uint32_t size = SOC_DISK_SIZE;
    if ((uint32_t)disk_pos >= size)
        return 0;
    if (count > size - (uint32_t)disk_pos)
        count = size - (uint32_t)disk_pos;
    if (count == 0)
        return 0;
    SOC_DISK_OFFSET = (uint32_t)disk_pos;
    SOC_DISK_ADDR = (uint32_t)(uintptr_t)buf;
    SOC_DISK_LEN = (uint32_t)count;
    SOC_DISK_CMD = 1;
    while (SOC_DISK_CMD != 0)
        ;
    disk_pos += count;
    return (ssize_t)count;
}

ssize_t write(int fd, const void *buf, size_t count)
{
    if (fd == 1 || fd == 2) {
        const char *p = buf;
        for (size_t i = 0; i < count; i++)
            SOC_CONSOLE = (unsigned char)p[i];
        return (ssize_t)count;
    }
    errno = EBADF;
    return -1;
}

off_t lseek(int fd, off_t offset, int whence)
{
    if (fd != DISK_FD || !disk_open) {
        errno = EBADF;
        return -1;
    }
    off_t base = whence == SEEK_SET ? 0
               : whence == SEEK_CUR ? disk_pos
               : (off_t)SOC_DISK_SIZE;
    if (base + offset < 0) {
        errno = EINVAL;
        return -1;
    }
    disk_pos = base + offset;
    return disk_pos;
}

int fstat(int fd, struct stat *st)
{
    memset(st, 0, sizeof *st);
    if (fd == DISK_FD && disk_open) {
        st->st_mode = S_IFREG;
        st->st_size = SOC_DISK_SIZE;
        return 0;
    }
    st->st_mode = S_IFCHR;
    return 0;
}

int stat(const char *path, struct stat *st)
{
    memset(st, 0, sizeof *st);
    if (is_wad(path) && SOC_DISK_SIZE != 0) {
        st->st_mode = S_IFREG;
        st->st_size = SOC_DISK_SIZE;
        return 0;
    }
    errno = ENOENT;
    return -1;
}

int isatty(int fd) { return fd <= 2; }
int mkdir(const char *path, mode_t mode) { (void)path; (void)mode; errno = EROFS; return -1; }
int unlink(const char *path) { (void)path; errno = ENOENT; return -1; }
int rename(const char *a, const char *b) { (void)a; (void)b; errno = ENOENT; return -1; }
int remove(const char *path) { (void)path; errno = ENOENT; return -1; }
pid_t getpid(void) { return 1; }
int kill(pid_t pid, int sig) { (void)pid; (void)sig; errno = EINVAL; return -1; }

int gettimeofday(struct timeval *tv, void *tz)
{
    (void)tz;
    uint64_t us = soc_cycles() / (SOC_CLK_HZ / 1000000u);
    tv->tv_sec = (time_t)(us / 1000000u);
    tv->tv_usec = (suseconds_t)(us % 1000000u);
    return 0;
}
