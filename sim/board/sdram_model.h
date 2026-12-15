// sdram_model.h - cycle-accurate behavioral model of a 512 Mbit x16 SDR SDRAM
// (ISSI IS42S16320D/F -7 class, as on the DE1-SoC): 4 banks x 8192 rows x
// 1024 columns x 16 bit, with command-timing checks.
//
// Call edge() once per SDRAM clock rising edge with the pin values the
// controller is driving at that moment. It returns what the SDRAM drives on
// DQ until the next SDRAM edge. In the Verilator testbench the SDRAM clock is
// the inverted system clock, so edge() is called on every falling edge of clk
// and the controller samples the returned value on the following rising edge.
//
// Checked (times in ns, edge n at n * tCK):
//   power-up: only NOP/INHIBIT, CKE high, DQM high for >= T_POWERUP; then
//             PRECHARGE ALL, >= 2 AUTO REFRESH and LOAD MODE before any ACT
//   mode:     CAS latency 2/3 (and tCK >= tCK(CL)), sequential burst,
//             programmed burst length (1/2/4/8), burst write, reserved = 0
//   ACT:      bank idle, tRP after (auto)precharge, tRC (ACT-ACT same bank),
//             tRRD, tRFC after REF, tMRD after LOAD MODE
//   RD/WR:    bank active, no auto-precharge pending, tRCD, no burst
//             interrupted, write data driven by the controller on each beat
//   PRE:      tRAS, tWR after last write beat, no burst in flight
//   REF:      all banks idle (tRP satisfied), tRFC, refresh interval
//             (64 ms / 8192 = 7812.5 ns max between REF commands) and row
//             retention (64 ms per row, rows refreshed by REF in order)
//   DQ bus:   contention (model driving while controller output enabled)
#pragma once
#include <cstdint>
#include <algorithm>
#include <cstdio>
#include <random>
#include <vector>

struct SdramPins {
    unsigned cs_n, ras_n, cas_n, we_n, cke;
    unsigned ba, a, dqm, dq_oe, dq_o;
};

class SdramModel {
public:
    // Datasheet values (ns), IS42S16320F-7.
    double tRCD = 15, tRP = 15, tRC = 60, tRAS = 37, tWR = 14, tMRD = 14,
           tRRD = 14, tRFC = 60, tCK_CL2 = 7.5, tCK_CL3 = 7.0;
    double T_POWERUP = 200000;                 // what the controller promises (>= 100 us datasheet)
    double T_REFI = 64e6 / 8192;               // 7812.5 ns
    double T_RETENTION = 64e6;

    static const int BANKS = 4, ROWS = 8192, COLS = 1024;

    double tck;
    long n = -1;                                // current edge number
    int errors = 0;
    int max_report = 20;

    // statistics
    long n_act = 0, n_rd = 0, n_wr = 0, n_ref = 0, n_pre = 0;
    double max_ref_gap = 0;
    double first_cmd_time = -1;
    int cl = 0, bl = 0;

    explicit SdramModel(double tck_ns, uint32_t seed = 1) : tck(tck_ns), mem((size_t)BANKS * ROWS * COLS)
    {
        std::mt19937 rng(seed);
        for (auto &w : mem) w = (uint16_t)rng();   // power-up content is garbage
        row_refreshed.assign((size_t)BANKS * ROWS, 0.0);
        for (auto &b : bank) b = Bank{};
        for (auto &s : sched) s = Slot{};
    }

    struct Drive { bool en; uint16_t data; };

    Drive edge(const SdramPins &p)
    {
        n++;
        double t = n * tck;
        update_banks(t);

        // DQ contention: we drove during (n-1, n]; the controller's outputs
        // change at mid-interval, so its value at this edge and the previous
        // one both overlap our drive window.
        if (drive_now.en && (p.dq_oe || prev_dq_oe))
            err(t, "DQ bus contention (controller drives while SDRAM outputs read data)");
        prev_dq_oe = p.dq_oe;

        if (!p.cke) err(t, "CKE low (power-down/self-refresh not supported by model)");

        // Write burst beats after the first one.
        if (wr_left > 0) {
            write_beat(t, p, wr_bank, wr_row, wr_col);
            wr_col = (wr_col & ~(bl - 1)) | ((wr_col + 1) & (bl - 1));
            wr_left--;
        }

        // DQM for reads has a 2-clock latency.
        if (p.dqm) slot(n + 2).masked = true;

        bool cmd = !p.cs_n && !(p.ras_n && p.cas_n && p.we_n);
        if (cmd) {
            if (first_cmd_time < 0) {
                first_cmd_time = t;
                if (t < T_POWERUP) err(t, "first command before power-up wait (%.0f ns)", T_POWERUP);
            }
        } else if (first_cmd_time < 0) {
            if (p.dqm != 3) err(t, "DQM not high during power-up wait");
        }

        if (cmd) {
            unsigned c = (p.ras_n << 2) | (p.cas_n << 1) | p.we_n;
            switch (c) {
            case 3: cmd_act(t, p); break;          // 011
            case 5: cmd_rw(t, p, false); break;    // 101
            case 4: cmd_rw(t, p, true); break;     // 100
            case 2: cmd_pre(t, p); break;          // 010
            case 1: cmd_ref(t); break;             // 001
            case 0: cmd_mrs(t, p); break;          // 000
            default: err(t, "BURST TERMINATE not expected");
            }
        }

        // Output for the interval (n, n+1]: the word due at edge n+1.
        Slot &s = slot(n + 1);
        Drive d{false, 0};
        if (s.valid) {
            d.en = true;
            d.data = s.masked ? (uint16_t)0xdead : s.data;   // masked -> Hi-Z; garbage here
        }
        slot(n).valid = false;
        slot(n).masked = false;
        drive_now = d;
        return d;
    }

    // Call at the end of the simulation.
    void finish(double t_end)
    {
        if (n_ref > 0) {
            double gap = t_end - last_ref;
            if (gap > max_ref_gap) max_ref_gap = gap;
            if (gap > T_REFI) err(t_end, "no REF for %.1f ns at end of run", gap);
        }
    }

    uint16_t peek(int b, int r, int c) const { return mem[idx(b, r, c)]; }
    // Backdoor write (testbench preload, no timing checks).
    void poke(int b, int r, int c, uint16_t v) { mem[idx(b, r, c)] = v; }

private:
    struct Bank {
        bool active = false;
        bool ap = false;          // auto-precharge pending
        int row = 0;
        double t_act = -1e18, t_pre = -1e18, t_last_wr = -1e18;
        double burst_end = -1e18; // time of the last beat of the last burst
    };
    struct Slot { bool valid = false, masked = false; uint16_t data = 0; };

    std::vector<uint16_t> mem;
    std::vector<double> row_refreshed;
    Bank bank[BANKS];
    Slot sched[16];
    Drive drive_now{false, 0};
    unsigned prev_dq_oe = 0;
    double last_act_any = -1e18, last_ref = -1e18, last_mrs = -1e18;
    double rd_cmd_end = -1e18;
    bool mode_set = false, pre_all_done = false;
    int refs_after_pre = 0;
    int ref_row = 0;
    int wr_left = 0, wr_bank = 0, wr_row = 0, wr_col = 0;

    static size_t idx(int b, int r, int c) { return ((size_t)b * ROWS + r) * COLS + c; }
    Slot &slot(long e) { return sched[e & 15]; }

    void err(double t, const char *msg) { err(t, "%s", msg); }

    template <typename... A>
    void err(double t, const char *fmt, A... a)
    {
        if (errors++ < max_report) {
            std::printf("SDRAM MODEL ERROR @%.1f ns (edge %ld): ", t, n);
            std::printf(fmt, a...);
            std::printf("\n");
        }
    }

    void update_banks(double t)
    {
        for (auto &b : bank)
            if (b.ap && t >= b.t_pre) { b.ap = false; b.active = false; }
    }

    bool bank_idle(int i, double t) const
    {
        const Bank &b = bank[i];
        return !b.active && !b.ap && t - b.t_pre >= tRP - 1e-9;
    }

    void check_retention(double t, int b, int r)
    {
        double &tr = row_refreshed[(size_t)b * ROWS + r];
        if (t - tr > T_RETENTION) err(t, "row b%d r%d not refreshed for %.3f ms: data lost", b, r, (t - tr) / 1e6);
        tr = t;
    }

    void cmd_act(double t, const SdramPins &p)
    {
        n_act++;
        int b = p.ba & 3, r = p.a & 0x1fff;
        if (!mode_set || !pre_all_done || refs_after_pre < 2)
            err(t, "ACT before initialisation (mode=%d pre=%d refs=%d)", mode_set, pre_all_done, refs_after_pre);
        Bank &B = bank[b];
        if (B.active || B.ap) err(t, "ACT to active bank %d", b);
        else if (t - B.t_pre < tRP - 1e-9) err(t, "tRP violated on bank %d (%.1f ns)", b, t - B.t_pre);
        if (t - B.t_act < tRC - 1e-9) err(t, "tRC violated on bank %d (%.1f ns)", b, t - B.t_act);
        if (t - last_act_any < tRRD - 1e-9) err(t, "tRRD violated (%.1f ns)", t - last_act_any);
        if (t - last_ref < tRFC - 1e-9) err(t, "ACT within tRFC of REF (%.1f ns)", t - last_ref);
        if (t - last_mrs < tMRD - 1e-9 || t - last_mrs < 2 * tck - 1e-9) err(t, "ACT within tMRD of LOAD MODE");
        check_retention(t, b, r);
        B.active = true; B.ap = false; B.row = r; B.t_act = t;
        last_act_any = t;
    }

    void cmd_rw(double t, const SdramPins &p, bool wr)
    {
        int b = p.ba & 3, c = p.a & 0x3ff;
        bool ap = (p.a >> 10) & 1;
        Bank &B = bank[b];
        if (wr) n_wr++; else n_rd++;
        if (!B.active || B.ap) { err(t, "%s to idle/precharging bank %d", wr ? "WRITE" : "READ", b); return; }
        if (t - B.t_act < tRCD - 1e-9) err(t, "tRCD violated on bank %d (%.1f ns)", b, t - B.t_act);
        if (t < rd_cmd_end - 1e-9) err(t, "burst interrupted (read burst in flight)");
        if (wr_left > 0) err(t, "burst interrupted (write burst in flight)");
        if ((p.a >> 11) & 3) err(t, "A[12:11] not zero in column command");
        double last_beat = t + (bl - 1) * tck;
        if (wr) {
            // first beat now
            write_beat(t, p, b, B.row, c);
            wr_bank = b; wr_row = B.row;
            wr_col = (c & ~(bl - 1)) | ((c + 1) & (bl - 1));
            wr_left = bl - 1;
            B.t_last_wr = last_beat;
            if (ap) {
                B.ap = true;
                B.t_pre = std::max(last_beat + tWR, B.t_act + tRAS);
            }
        } else {
            for (int i = 0; i < bl; i++) {
                int cc = (c & ~(bl - 1)) | ((c + i) & (bl - 1));
                Slot &s = slot(n + cl + i);
                s.valid = true;
                s.data = mem[idx(b, B.row, cc)];
                // masked flag already set by DQM history for this edge (if any)
            }
            rd_cmd_end = t + bl * tck;
            if (ap) {
                B.ap = true;
                B.t_pre = std::max(t + bl * tck, B.t_act + tRAS);
            }
        }
        B.burst_end = last_beat;
    }

    void write_beat(double t, const SdramPins &p, int b, int r, int c)
    {
        if (!p.dq_oe) err(t, "write beat but controller not driving DQ");
        uint16_t &w = mem[idx(b, r, c)];
        uint16_t m = (uint16_t)(((p.dqm & 1) ? 0x00ff : 0) | ((p.dqm & 2) ? 0xff00 : 0));
        w = (uint16_t)((w & m) | (p.dq_o & ~m));
    }

    void precharge_bank(double t, int i)
    {
        Bank &B = bank[i];
        if (B.ap) { err(t, "PRECHARGE to bank %d with auto-precharge pending", i); return; }
        if (!B.active) return;                 // precharging an idle bank is a NOP
        if (t - B.t_act < tRAS - 1e-9) err(t, "tRAS violated on bank %d (%.1f ns)", i, t - B.t_act);
        if (t - B.t_last_wr < tWR - 1e-9) err(t, "tWR violated on bank %d", i);
        if (t < B.burst_end) err(t, "PRECHARGE truncates burst on bank %d", i);
        B.active = false;
        B.t_pre = t;
    }

    void cmd_pre(double t, const SdramPins &p)
    {
        n_pre++;
        if ((p.a >> 10) & 1) {
            for (int i = 0; i < BANKS; i++) precharge_bank(t, i);
            pre_all_done = true;
            refs_after_pre = 0;
        } else {
            precharge_bank(t, p.ba & 3);
        }
    }

    void cmd_ref(double t)
    {
        n_ref++;
        for (int i = 0; i < BANKS; i++)
            if (!bank_idle(i, t)) err(t, "REF with bank %d not idle", i);
        if (t - last_ref < tRFC - 1e-9) err(t, "tRFC violated (%.1f ns)", t - last_ref);
        if (t - last_mrs < 2 * tck - 1e-9) err(t, "REF within tMRD of LOAD MODE");
        if (t - last_act_any < tRC - 1e-9) err(t, "REF within tRC of ACT");
        if (n_ref > 1) {
            double gap = t - last_ref;
            if (gap > max_ref_gap) max_ref_gap = gap;
            if (gap > T_REFI) err(t, "refresh interval %.1f ns > %.1f ns", gap, T_REFI);
        }
        last_ref = t;
        if (pre_all_done) refs_after_pre++;
        for (int b = 0; b < BANKS; b++) check_retention(t, b, ref_row);
        ref_row = (ref_row + 1) % ROWS;
    }

    void cmd_mrs(double t, const SdramPins &p)
    {
        for (int i = 0; i < BANKS; i++)
            if (!bank_idle(i, t)) err(t, "LOAD MODE with bank %d not idle", i);
        if (t - last_ref < tRFC - 1e-9) err(t, "LOAD MODE within tRFC");
        if (p.ba != 0) err(t, "LOAD MODE with BA != 0 (extended mode not supported)");
        unsigned a = p.a;
        unsigned bl_code = a & 7, bt = (a >> 3) & 1, cl_code = (a >> 4) & 7, op = (a >> 7) & 3,
                 wb = (a >> 9) & 1, res = (a >> 10) & 7;
        if (bl_code > 3) err(t, "unsupported burst length code %u", bl_code);
        if (bt) err(t, "interleaved burst not supported");
        if (cl_code != 2 && cl_code != 3) err(t, "illegal CAS latency %u", cl_code);
        if (cl_code == 2 && tck < tCK_CL2) err(t, "tCK %.2f ns too short for CL2", tck);
        if (cl_code == 3 && tck < tCK_CL3) err(t, "tCK %.2f ns too short for CL3", tck);
        if (op) err(t, "operating mode bits not zero");
        if (wb) err(t, "single-location write mode not expected");
        if (res) err(t, "reserved mode bits not zero");
        bl = 1 << (bl_code & 3);
        cl = (int)cl_code;
        mode_set = true;
        last_mrs = t;
    }
};
