// Verilator testbench for sdram_ctrl at 50 MHz, CL2, against sdram_model.h.
//
// Clocking: the SDRAM clock is the inverted system clock, so the model's
// edge() runs on every falling edge of clk; the value it returns is on
// sdram_dq_i when the controller samples DQ on the next rising edge.
//
// The CPU-side driver behaves like PicoRV32: it holds valid/addr/wdata/wstrb
// until it sees ready, and may start the next access in the very next cycle
// (back-to-back). The old request stays on the bus at the edge where the CPU
// samples ready, exactly as with PicoRV32. Data is checked against a byte-level reference memory
// (bytes never written are not compared: SDRAM power-up content is random).
//
// Phases: init, address-bit aliasing, all byte strobes, bank/row-edge words,
// random traffic (random/local/row-boundary addresses, random strobes and
// gaps incl. back-to-back), 70 ms idle (refresh only; the model checks
// every row is refreshed within 64 ms), read-back of everything written.
#include "Vsdram_ctrl.h"
#include "verilated.h"
#include "sdram_model.h"
#include <cstdio>
#include <cstdlib>
#include <random>
#include <unordered_map>
#include <vector>

static const double TCK = 20.0;                // 50 MHz
static Vsdram_ctrl *dut;
static SdramModel *mdl;
static long cyc = 0;
static int errors = 0;
static std::mt19937 rng(12345);

struct RefWord { uint32_t data = 0, known = 0; };
static std::unordered_map<uint32_t, RefWord> ref;

// latency statistics (cycles mem_valid is high, incl. the ready cycle)
struct Lat { long n = 0, sum = 0, mn = 1 << 30, mx = 0;
    void add(long l) { n++; sum += l; if (l < mn) mn = l; if (l > mx) mx = l; }
    double avg() const { return n ? (double)sum / n : 0; } };
static Lat lat_rd, lat_wr, lat_rd_b2b, lat_wr_b2b;

static void fail(const char *msg, uint32_t a, uint32_t got, uint32_t exp)
{
    if (errors++ < 20)
        std::printf("FAIL @cyc %ld: %s addr=0x%06x got=0x%08x exp=0x%08x\n", cyc, msg, a, got, exp);
}

// One clock: falling edge (SDRAM edge), then rising edge (controller).
static void tick()
{
    dut->clk = 0;
    dut->eval();
    SdramPins p{dut->sdram_cs_n, dut->sdram_ras_n, dut->sdram_cas_n, dut->sdram_we_n, dut->sdram_cke,
                dut->sdram_ba, dut->sdram_a, dut->sdram_dqm, dut->sdram_dq_oe, dut->sdram_dq_o};
    SdramModel::Drive d = mdl->edge(p);
    if (d.en) dut->sdram_dq_i = d.data;
    else if (dut->sdram_dq_oe) dut->sdram_dq_i = dut->sdram_dq_o;
    else dut->sdram_dq_i = (uint16_t)rng();    // floating bus
    dut->eval();
    dut->clk = 1;
    dut->eval();
    cyc++;
}

// Perform one access. The request is placed on the bus right after a rising
// edge (as PicoRV32 does), so the controller first sees it on the next edge.
// b2b only tags the latency statistics (no idle cycle before this request).
static uint32_t access(uint32_t wa, uint32_t wdata, unsigned wstrb, bool b2b)
{
    dut->valid = 1;
    dut->addr = wa;
    dut->wdata = wdata;
    dut->wstrb = wstrb;
    long start = cyc;
    for (;;) {
        tick();
        if (dut->ready) break;
        if (cyc - start > 1000) { fail("timeout", wa, 0, 0); break; }
    }
    uint32_t rd = dut->rdata;
    // The CPU samples ready/rdata at the next edge; like PicoRV32 the old
    // request is still on the bus at that edge (it only changes after it),
    // so the controller must not start a second access from it.
    tick();
    if (dut->ready) fail("ready longer than one cycle", wa, 0, 0);
    long lat = cyc - start;                    // edges with valid high, incl. the sampling edge
    if (wstrb) { lat_wr.add(lat); if (b2b) lat_wr_b2b.add(lat); }
    else       { lat_rd.add(lat); if (b2b) lat_rd_b2b.add(lat); }

    RefWord &r = ref[wa];
    if (wstrb) {
        uint32_t m = 0;
        for (int i = 0; i < 4; i++) if (wstrb >> i & 1) m |= 0xffu << (8 * i);
        r.data = (r.data & ~m) | (wdata & m);
        r.known |= m;
    } else if ((rd & r.known) != (r.data & r.known)) {
        fail("read mismatch", wa, rd, r.data);
    }
    return rd;
}

static void idle(long n)
{
    dut->valid = 0;
    dut->wstrb = 0;
    for (long i = 0; i < n; i++) {
        tick();
        if (dut->ready) fail("spurious ready", 0, 0, 0);
    }
}

// The next access starts after `gap` idle cycles; gap 0 = back-to-back.
static uint32_t op(uint32_t wa, uint32_t wdata, unsigned wstrb, long gap)
{
    // gap 0: the new request appears right after the edge at which the CPU
    // sampled ready (PicoRV32's tightest back-to-back timing).
    if (gap > 0) idle(gap);
    return access(wa & 0xffffff, wdata, wstrb, gap == 0);
}

// word address = {row[12:0], bank[1:0], colword[8:0]} (controller mapping)
static uint32_t wa_of(unsigned row, unsigned bank, unsigned colw) { return (row << 11) | (bank << 9) | colw; }

int main(int argc, char **argv)
{
    Verilated::commandArgs(argc, argv);
    dut = new Vsdram_ctrl;
    mdl = new SdramModel(TCK, 777);
    long n_random = 300000;
    for (int i = 1; i < argc; i++)
        if (std::sscanf(argv[i], "+ops=%ld", &n_random) == 1) {}

    // reset (rst_n starts high so the async reset sees a falling edge)
    dut->rst_n = 1; dut->clk = 1; dut->eval();
    dut->rst_n = 0; dut->eval();
    dut->valid = 0; dut->addr = 0; dut->wdata = 0; dut->wstrb = 0;
    for (int i = 0; i < 5; i++) tick();
    dut->rst_n = 1;
    long t0 = cyc;
    while (!dut->init_done && cyc - t0 < 100000) tick();
    if (!dut->init_done) { std::printf("FAIL: init_done never asserted\n"); return 1; }
    double t_init = (cyc - t0) * TCK / 1000.0;
    tick();                                    // let the model see LOAD MODE
    std::printf("init_done after %ld cycles (%.1f us); mode CL=%d BL=%d\n", cyc - 1 - t0, t_init, mdl->cl, mdl->bl);
    if ((mdl->cl != 2 && mdl->cl != 3) || mdl->bl != 2) { std::printf("FAIL: mode register\n"); errors++; }
    // valid asserted during the last init cycles must simply wait: done above.

    // 1. address-bit aliasing: every address bit selects a distinct word
    std::vector<uint32_t> alias_addrs{0};
    for (int b = 0; b < 24; b++) alias_addrs.push_back(1u << b);
    alias_addrs.push_back(0xffffff);
    for (uint32_t a : alias_addrs) op(a, 0xa5000000u ^ (a * 0x9e3779b9u), 0xf, 0);
    for (uint32_t a : alias_addrs) op(a, 0, 0, 0);

    // 2. every byte-strobe pattern on one word
    for (unsigned s = 1; s < 16; s++) {
        op(0x123456, rng(), s, 1);
        op(0x123456, 0, 0, 0);
    }

    // 3. bank / row edges: first and last word of rows 0, 1, 8191 in all banks,
    //    written back-to-back then read back back-to-back
    std::vector<uint32_t> edge_addrs;
    for (unsigned bank = 0; bank < 4; bank++)
        for (unsigned row : {0u, 1u, 4096u, 8191u})
            for (unsigned cw : {0u, 1u, 510u, 511u}) edge_addrs.push_back(wa_of(row, bank, cw));
    for (uint32_t a : edge_addrs) op(a, rng(), 0xf, 0);
    for (uint32_t a : edge_addrs) op(a, 0, 0, 0);

    // 4. random traffic
    std::vector<uint32_t> local;
    for (int i = 0; i < 64; i++) local.push_back(rng() & 0xffffff);
    std::vector<uint32_t> written;
    for (long i = 0; i < n_random; i++) {
        uint32_t a;
        unsigned k = rng() % 100;
        if (k < 40) a = rng() & 0xffffff;                          // anywhere
        else if (k < 75) a = local[rng() % local.size()];           // hot set (RAW hits)
        else {                                                      // around row ends
            unsigned row = rng() % 8192, bank = rng() % 4;
            unsigned cw = (rng() & 1) ? 511 - rng() % 2 : rng() % 2;
            a = wa_of(row, bank, cw);
        }
        unsigned s = 0;
        if (rng() % 2) {
            s = (rng() % 3) ? 0xf : 1 + rng() % 15;
        } else if (!ref.count(a)) {
            s = 0xf;                                                // make reads useful
        }
        long gap;
        unsigned g = rng() % 1000;
        if (g < 600) gap = 0;
        else if (g < 900) gap = 1 + rng() % 5;
        else if (g < 998) gap = 10 + rng() % 300;
        else gap = 5000 + rng() % 30000;                            // spans several refreshes
        op(a, rng(), s, gap);
        if (s) written.push_back(a);
    }

    // 5. long idle: refresh only, 70 ms (> 64 ms retention)
    long idle_cycles = 3500000;
    idle(idle_cycles);

    // 6. read back everything ever written
    long nrb = 0;
    for (auto &kv : ref) { op(kv.first, 0, 0, 0); nrb++; }

    mdl->finish(cyc * TCK);
    double sim_ms = cyc * TCK / 1e6;
    std::printf("simulated %ld cycles (%.1f ms); %ld random ops, %ld words read back after %.0f ms idle\n",
                cyc, sim_ms, n_random, nrb, idle_cycles * TCK / 1e6);
    std::printf("SDRAM cmds: ACT %ld READ %ld WRITE %ld REF %ld PRE %ld; max REF gap %.1f ns (limit %.1f)\n",
                mdl->n_act, mdl->n_rd, mdl->n_wr, mdl->n_ref, mdl->n_pre, mdl->max_ref_gap, mdl->T_REFI);
    std::printf("latency (cycles valid high, incl. ready cycle):\n");
    std::printf("  read : avg %.2f min %ld max %ld (n=%ld); back-to-back avg %.2f\n",
                lat_rd.avg(), lat_rd.mn, lat_rd.mx, lat_rd.n, lat_rd_b2b.avg());
    std::printf("  write: avg %.2f min %ld max %ld (n=%ld); back-to-back avg %.2f\n",
                lat_wr.avg(), lat_wr.mn, lat_wr.mx, lat_wr.n, lat_wr_b2b.avg());

    int total = errors + mdl->errors;
    if (total == 0 && mdl->n_ref > 0 && mdl->max_ref_gap <= mdl->T_REFI && t_init >= 200.0)
        std::printf("PASS: sdram_ctrl (%ld accesses, 0 data errors, 0 timing violations)\n",
                    lat_rd.n + lat_wr.n);
    else
        std::printf("FAIL: sdram_ctrl (%d data errors, %d model timing errors)\n", errors, mdl->errors);
    delete dut;
    delete mdl;
    return total ? 1 : 0;
}
