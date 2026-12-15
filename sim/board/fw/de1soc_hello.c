// de1soc_hello.c - board bring-up test for rtl/board/de1soc/de1soc_top.sv.
//
// Loaded over the (simulated) JTAG loader by sim/board/tb_de1soc.cpp, and
// usable on the real board too (load.tcl with any small file as "WAD").
// Prints to the console UART, checks the timer and external memory, reads
// the WAD header the loader wrote at 0x02000000, waits for a key, draws a
// 320x200 test pattern and exits with 0 on success.
#include <stdint.h>

#define REG(a) (*(volatile uint32_t *)(a))
#define CONSOLE  REG(0x10000000u)
#define TIMER_LO REG(0x10000008u)
#define KEY      REG(0x10000010u)
#define FRAME    REG(0x10000014u)
#define FB       ((volatile uint32_t *)0x20000000u)
#define WAD_HDR  ((volatile uint32_t *)0x02000000u)
#define WAD_DATA ((volatile uint8_t *)0x02000010u)

static void put_char(char c) { CONSOLE = (uint8_t)c; }

static void put_text(const char *s)
{
    while (*s)
        put_char(*s++);
}

static void put_hex(uint32_t v)
{
    put_text("0x");
    for (int i = 28; i >= 0; i -= 4)
        put_char("0123456789ABCDEF"[(v >> i) & 15u]);
}

static uint32_t pattern(uint32_t x, uint32_t y)
{
    return (((x * 13u) & 255u) << 16) | (((y * 19u) & 255u) << 8) | ((x ^ y) & 255u);
}

static int test_memory(void)
{
    // Word, halfword and byte accesses spread over the 64 MiB, avoiding
    // the program (first 1 MiB) and the WAD area (0x02000000..).
    static const uint32_t addrs[] = {
        0x00100000u, 0x00FFFFF0u, 0x01000000u, 0x01FFFFFCu, 0x03000000u, 0x03FFFFFCu,
    };
    const unsigned n = sizeof addrs / sizeof addrs[0];

    for (unsigned i = 0; i < n; i++)
        REG(addrs[i]) = 0xA5000000u ^ addrs[i];
    for (unsigned i = 0; i < n; i++)
        if (REG(addrs[i]) != (0xA5000000u ^ addrs[i]))
            return 0;

    volatile uint8_t *b = (volatile uint8_t *)0x00200000u;
    volatile uint16_t *h = (volatile uint16_t *)0x00200000u;
    REG(0x00200000u) = 0x11223344u;
    b[1] = 0xEE;
    h[1] = 0xBEEF;
    if (REG(0x00200000u) != 0xBEEFEE44u)
        return 0;
    return 1;
}

int main(void)
{
    put_text("Hello DE1-SoC\n");

    uint32_t t0 = TIMER_LO;
    while (TIMER_LO - t0 < 1000u)
        ;
    put_text("Timer OK\n");

    // More bytes than the 256-byte UART FIFO: the CPU must stall, not drop.
    for (int i = 0; i < 400; i++)
        put_char(i % 80 == 79 ? '\n' : '.');
    put_char('\n');

    if (!test_memory()) {
        put_text("SDRAM FAIL\n");
        return 2;
    }
    put_text("SDRAM OK\n");

    if (WAD_HDR[0] != 0x30444157u) {
        put_text("WAD magic FAIL ");
        put_hex(WAD_HDR[0]);
        put_char('\n');
        return 3;
    }
    uint32_t size = WAD_HDR[1];
    uint32_t sum = 0;
    for (uint32_t i = 0; i < size; i++)
        sum = sum * 31u + WAD_DATA[i];
    put_text("WAD size ");
    put_hex(size);
    put_text(" sum ");
    put_hex(sum);
    put_char('\n');

    for (uint32_t y = 0; y < 200; y++)
        for (uint32_t x = 0; x < 320; x++)
            FB[y * 320 + x] = pattern(x, y);
    FRAME = 1;
    put_text("Frame OK\n");

    put_text("Press a key\n");
    uint32_t ev = 0;
    t0 = TIMER_LO;
    while (!(ev & 0x80000000u)) {
        ev = KEY;
        if (TIMER_LO - t0 > 50000000u) {
            put_text("Key timeout\n");
            return 4;
        }
    }
    put_text("Key ");
    put_hex(ev);
    put_char('\n');

    put_text("Done\n");
    return 0;
}
