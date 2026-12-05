/*
 * ps3recomp - tests/lwsync_stress/main.cpp
 *
 * Stress test for the sysPrxForUser lightweight sync HLE the games use:
 * sys_lwmutex_*, sys_lwcond_* and sys_spinlock_* in runtime/ppu/ppu_sysprx.cpp.
 * Sibling of tests/sync_stress (which covers the lv2 kernel objects).
 *
 * ppu_sysprx.cpp keeps those handlers static and is normally built against a
 * game's lifted ppu_recomp.h, so this test #includes the .cpp itself (with the
 * small ppu_recomp.h next to this file) and stubs the few runtime symbols the
 * rest of that file refers to. No game, no lifted code.
 *
 * Meant to run under ThreadSanitizer as well as plain (see CMakeLists.txt).
 *
 * Usage: lwsync_stress [seed] [mode]
 *   mode: game   (default) the inFamous launch config: fast lock word, fair
 *                handoff, per-object lwcond, poll waits + strict waits at one
 *                call site (as PS3_LWCOND_STRICT_LR does for the movie player)
 *         strict every lwcond wait strict (PS3_LWCOND_STRICT=1)
 *         old    old global lwcond structure (LWCOND_PER_OBJ=0)
 *         sem    semaphore lwmutex model (PS3_LWM_FAST=0)
 *   Untimed strict waits never wake by themselves here (PS3_LWCOND_MAX_MS=0),
 *   so a lost wakeup hangs; the watchdog turns that into a FAIL.
 *
 * Exit 0 = pass. Nonzero = a check failed (stderr says which).
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ---- the code under test ------------------------------------------------ */
#include "../../runtime/ppu/ppu_sysprx.cpp"

#include <thread>
#include <vector>
#include <atomic>
#include <random>
#include <string>

/* ---------------------------------------------------------------------------
 * Guest memory and the runtime symbols ppu_sysprx.cpp refers to.
 *
 * vm_read32/vm_write32 are big-endian 4-byte accesses like the real ones. An
 * aligned 4-byte access is single-copy atomic on PPC and on arm64; the lwmutex
 * code relies on that for its owner/recursion stamps (only the holder writes
 * them, other threads only compare them with their own id). So by default the
 * stubs are relaxed atomics: same instructions on arm64, and TSAN then checks
 * the host-side synchronisation and the payload the lock protects instead of
 * reporting every owner peek. LWS_PLAIN_VM=1 makes them plain memcpy accesses
 * (shows the owner/recursion peeks as races).
 * -------------------------------------------------------------------------*/
#define GUEST_MEM_SIZE (1u << 20)
alignas(64) static uint8_t g_guest_mem[GUEST_MEM_SIZE];
extern "C" { uint8_t* vm_base = g_guest_mem; }
static int g_plain_vm = 0;

static inline uint32_t bswap32_(uint32_t v) { return __builtin_bswap32(v); }
extern "C" uint32_t vm_read32(uint64_t a)
{
    uint32_t v;
    if (g_plain_vm) memcpy(&v, g_guest_mem + a, 4);
    else v = __atomic_load_n((uint32_t*)(g_guest_mem + a), __ATOMIC_RELAXED);
    return bswap32_(v);
}
extern "C" void vm_write32(uint64_t a, uint32_t v)
{
    v = bswap32_(v);
    if (g_plain_vm) memcpy(g_guest_mem + a, &v, 4);
    else __atomic_store_n((uint32_t*)(g_guest_mem + a), v, __ATOMIC_RELAXED);
}
extern "C" uint64_t vm_read64(uint64_t a) { return ((uint64_t)vm_read32(a) << 32) | vm_read32(a + 4); }
extern "C" void vm_write64(uint64_t a, uint64_t v) { vm_write32(a, (uint32_t)(v >> 32)); vm_write32(a + 4, (uint32_t)v); }

extern "C" {
void ps3_hle_register_ctx(uint32_t, const char*, void (*)(ppu_context*)) {}
volatile long long g_gcm_ref_pub_count = 0;
unsigned long long ppu_thread_cpu_us(unsigned) { return 0; }
unsigned ppu_thread_prof_pc(unsigned) { return 0; }
volatile int g_ab_mask = 0;
int64_t sys_ppu_thread_create(ppu_context*) { return 0; }
int64_t sys_ppu_thread_exit(ppu_context*) { return 0; }
unsigned int cellGcmSetupContext(unsigned int, unsigned int, unsigned int, unsigned int, CellGcmGuestAlloc, CellGcmGuestWrite32) { return 0; }
void cellGcm_fifo_recycle(unsigned int) {}
void ppu_register_function(uint64_t, void (*)(ppu_context*)) {}
void ps3_net_host_register(unsigned int (*)(unsigned int, unsigned int)) {}
void spu_raw_note_image(uint32_t, uint32_t) {}
#if defined(__APPLE__)
volatile int64_t g_ss_clock_off_ns = 0;
#endif
}

/* ---------------------------------------------------------------------------
 * Harness
 * -------------------------------------------------------------------------*/
#define LWS_ETIMEDOUT 0x8001000Bu
#define CELL_EBUSY_SPIN 0x8001000Au
static std::atomic<int> g_fail{0};
static std::atomic<long long> g_progress{0};
static std::atomic<int> g_test_done{0};
static const char* g_test_name = "";

#define CHECK(cond, ...) do { if (!(cond)) { \
    if (g_fail.fetch_add(1) < 20) { fprintf(stderr, "FAIL [%s] %s:%d: ", g_test_name, __FILE__, __LINE__); \
        fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } } while (0)

static uint32_t g_bump = 0x1000;   /* guest allocator, setup thread only */
static uint32_t galloc(uint32_t n) { uint32_t a = g_bump; g_bump += (n + 63u) & ~63u; return a; }

struct Ctx {
    ppu_context c;
    explicit Ctx(uint32_t tid) { memset(&c, 0, sizeof c); c.thread_id = tid; c.gpr[1] = 0xF0000; }
    int32_t call(void (*fn)(ppu_context*), uint64_t a0 = 0, uint64_t a1 = 0, uint64_t lr = 0)
    { c.gpr[3] = a0; c.gpr[4] = a1; c.lr = lr; fn(&c); return (int32_t)(uint32_t)c.gpr[3]; }
};

static uint32_t owner_of(uint32_t lwm) { return vm_read32(lwm + LWM_OWNER); }
static uint32_t recur_of(uint32_t lwm) { return vm_read32(lwm + LWM_RECUR); }

/* Watchdog: no progress for this long = a lost wakeup or a deadlock. */
static void watchdog(int secs)
{
    long long last = -1; int still = 0;
    while (!g_test_done.load()) {
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
        long long p = g_progress.load();
        if (p != last) { last = p; still = 0; continue; }
        if (++still >= secs * 10) {
            fprintf(stderr, "FAIL [%s] watchdog: no progress for %d s (lost wakeup or deadlock), progress=%lld\n",
                    g_test_name, secs, p);
            fflush(stderr);
            _exit(3);
        }
    }
}

/* Lock lwm the way a guest would: infinite, timed (retry on ETIMEDOUT) or trylock (retry on EBUSY). */
static void lock_any(Ctx& x, uint32_t lwm, std::mt19937& r, long long* timeouts)
{
    switch (r() % 3) {
    case 0: { int32_t rc = x.call(sys_lwmutex_lock, lwm, 0); CHECK(rc == 0, "lock rc=0x%08X", (uint32_t)rc); break; }
    case 1:
        for (;;) {
            int32_t rc = x.call(sys_lwmutex_lock, lwm, 20 + r() % 400);
            if (rc == 0) break;
            CHECK((uint32_t)rc == LWS_ETIMEDOUT, "timed lock rc=0x%08X", (uint32_t)rc);
            if (timeouts) (*timeouts)++;
        }
        break;
    default:
        for (unsigned n = 0;; n++) {
            int32_t rc = x.call(sys_lwmutex_trylock, lwm);
            if (rc == 0) break;
            CHECK((uint32_t)rc == LWS_ETIMEDOUT, "trylock rc=0x%08X", (uint32_t)rc);   /* the HLE answers EBUSY as 0x8001000B */
            if (n & 7) std::this_thread::yield(); else std::this_thread::sleep_for(std::chrono::microseconds(20));
        }
        break;
    }
}

/* ---------------------------------------------------------------------------
 * T1: lwmutex mutual exclusion, recursion, timed and try locks.
 * -------------------------------------------------------------------------*/
static void t1_lwmutex(unsigned seed)
{
    g_test_name = "T1 lwmutex";
    enum { NT = 8, NM = 3, ITERS = 4000 };
    uint32_t lwm[NM], data[NM];
    int inside[NM] = {0};   /* plain on purpose: TSAN checks the lock orders it */
    for (int m = 0; m < NM; m++) {
        lwm[m] = galloc(24); data[m] = galloc(64);
        Ctx x(1); CHECK(x.call(sys_lwmutex_create, lwm[m], 0) == 0, "create");
    }
    std::atomic<long long> timeouts{0};
    std::vector<std::thread> th;
    for (int t = 0; t < NT; t++) th.emplace_back([&, t] {
        std::mt19937 r(seed * 977u + (unsigned)t);
        Ctx x(100 + t);
        long long to = 0;
        for (int i = 0; i < ITERS; i++) {
            int m = r() % NM;
            lock_any(x, lwm[m], r, &to);
            int depth = r() % 3;
            for (int d = 0; d < depth; d++) {
                int32_t rc = (r() & 1) ? x.call(sys_lwmutex_lock, lwm[m], 0) : x.call(sys_lwmutex_trylock, lwm[m]);
                CHECK(rc == 0, "recursive re-lock rc=0x%08X", (uint32_t)rc);
            }
            CHECK(owner_of(lwm[m]) == (uint32_t)(100 + t), "owner %u != self %d", owner_of(lwm[m]), 100 + t);
            CHECK(recur_of(lwm[m]) == (uint32_t)(depth + 1), "recur %u != %d", recur_of(lwm[m]), depth + 1);
            CHECK(inside[m] == 0, "two holders of mutex %d (%d and %d)", m, inside[m], 100 + t);
            inside[m] = 100 + t;
            /* payload: plain read-modify-write of guest words */
            uint32_t* p = (uint32_t*)(g_guest_mem + data[m]);
            uint32_t v = p[0]; if (r() % 8 == 0) std::this_thread::yield(); p[0] = v + 1; p[1] += 3;
            CHECK(inside[m] == 100 + t, "mutex %d stolen while held", m);
            inside[m] = 0;
            for (int d = 0; d <= depth; d++) CHECK(x.call(sys_lwmutex_unlock, lwm[m]) == 0, "unlock");
            g_progress++;
        }
        timeouts += to;
    });
    for (auto& t : th) t.join();
    long long sum = 0;
    for (int m = 0; m < NM; m++) {
        uint32_t* p = (uint32_t*)(g_guest_mem + data[m]);
        sum += p[0];
        CHECK(p[1] == 3u * p[0], "mutex %d payload torn: %u vs %u", m, p[1], p[0]);
        CHECK(owner_of(lwm[m]) == 0 && recur_of(lwm[m]) == 0, "mutex %d not free at end", m);
    }
    CHECK(sum == (long long)NT * ITERS, "lost updates: %lld != %d", sum, NT * ITERS);
    fprintf(stderr, "  T1 lwmutex: %d threads x %d, %lld timed-lock timeouts\n", NT, ITERS, timeouts.load());
}

/* ---------------------------------------------------------------------------
 * T2: lwcond producer/consumer (bounded ring per queue).
 *   waits: untimed and timed, poll and strict call sites, recursive holds;
 *   wakes: signal, signal_all, signal_to.
 * -------------------------------------------------------------------------*/
static const uint32_t STRICT_LR = 0x0018631Cu;
static const uint32_t POLL_LR   = 0x00442B80u;
struct Q { uint32_t lwm, not_empty, not_full, ring; };
enum { QCAP = 8 };
/* ring layout (guest words, plain, under the lwmutex): [0]=head [1]=count [2..2+QCAP)=items */

static int32_t do_wait(Ctx& x, uint32_t cond, std::mt19937& r, int strict_mode, bool& timed)
{
    timed = (r() % 4) == 0;
    uint64_t tmo = timed ? 100 + r() % 3000 : 0;
    uint64_t lr = (strict_mode || (r() & 1)) ? STRICT_LR : POLL_LR;
    return x.call(sys_lwcond_wait, cond, tmo, lr);
}
static void do_wake(Ctx& x, uint32_t cond, std::mt19937& r)
{
    switch (r() % 4) {
    case 0: x.call(sys_lwcond_signal_all, cond); break;
    case 1: x.call(sys_lwcond_signal_to, cond, 0xFFFFFFFFu); break;
    default: x.call(sys_lwcond_signal, cond); break;
    }
}

static void t2_lwcond(unsigned seed, int strict_mode)
{
    g_test_name = "T2 lwcond";
    enum { NQ = 2, NP = 3, NC = 3, ITEMS = 1500 };
    Q q[NQ];
    for (int i = 0; i < NQ; i++) {
        q[i].lwm = galloc(24); q[i].not_empty = galloc(8); q[i].not_full = galloc(8); q[i].ring = galloc(4 * (2 + QCAP));
        Ctx x(1);
        CHECK(x.call(sys_lwmutex_create, q[i].lwm, 0) == 0, "create");
        CHECK(x.call(sys_lwcond_create, q[i].not_empty, q[i].lwm) == 0, "cond create");
        CHECK(x.call(sys_lwcond_create, q[i].not_full, q[i].lwm) == 0, "cond create");
    }
    int done[NQ] = {0};          /* plain, under the queue's lwmutex */
    std::atomic<int> producers_left[NQ];
    for (int i = 0; i < NQ; i++) producers_left[i] = NP;
    std::atomic<long long> consumed{0}, sum{0}, tmo_rets{0}, waits{0};
    std::vector<std::thread> th;
    for (int qi = 0; qi < NQ; qi++) {
        for (int p = 0; p < NP; p++) th.emplace_back([&, qi, p] {
            std::mt19937 r(seed * 131u + 7u * (unsigned)qi + (unsigned)p);
            Ctx x(200 + qi * 16 + p);
            const uint32_t me = 200 + qi * 16 + p;
            Q& Qq = q[qi];
            uint32_t* ring = (uint32_t*)(g_guest_mem + Qq.ring);
            for (int i = 0; i < ITEMS; i++) {
                lock_any(x, Qq.lwm, r, nullptr);
                while (ring[1] == QCAP) {
                    bool timed; int32_t rc = do_wait(x, Qq.not_full, r, strict_mode, timed);
                    waits++;
                    if (rc) { tmo_rets++; CHECK(timed && (uint32_t)rc == LWS_ETIMEDOUT, "producer wait rc=0x%08X", (uint32_t)rc); }
                    CHECK(owner_of(Qq.lwm) == me && recur_of(Qq.lwm) == 1, "producer: lock not back after wait (owner %u recur %u)",
                          owner_of(Qq.lwm), recur_of(Qq.lwm));
                }
                uint32_t v = (uint32_t)(qi * 1000000 + p * 10000 + i + 1);
                ring[2 + (ring[0] + ring[1]) % QCAP] = v;
                ring[1]++;
                do_wake(x, Qq.not_empty, r);
                CHECK(x.call(sys_lwmutex_unlock, Qq.lwm) == 0, "unlock");
                g_progress++;
            }
            if (--producers_left[qi] == 0) {
                lock_any(x, Qq.lwm, r, nullptr);
                done[qi] = 1;
                x.call(sys_lwcond_signal_all, Qq.not_empty);
                x.call(sys_lwmutex_unlock, Qq.lwm);
            }
        });
        for (int c = 0; c < NC; c++) th.emplace_back([&, qi, c] {
            std::mt19937 r(seed * 733u + 11u * (unsigned)qi + (unsigned)c);
            const uint32_t me = 200 + qi * 16 + 8 + c;
            Ctx x(me);
            Q& Qq = q[qi];
            uint32_t* ring = (uint32_t*)(g_guest_mem + Qq.ring);
            for (;;) {
                lock_any(x, Qq.lwm, r, nullptr);
                const uint32_t depth = 1 + (r() % 4 == 0 ? 1 : 0);   /* sometimes wait with a recursive hold */
                if (depth == 2) CHECK(x.call(sys_lwmutex_lock, Qq.lwm, 0) == 0, "recursive lock");
                while (ring[1] == 0 && !done[qi]) {
                    bool timed; int32_t rc = do_wait(x, Qq.not_empty, r, strict_mode, timed);
                    waits++;
                    if (rc) { tmo_rets++; CHECK(timed && (uint32_t)rc == LWS_ETIMEDOUT, "consumer wait rc=0x%08X", (uint32_t)rc); }
                    CHECK(owner_of(Qq.lwm) == me && recur_of(Qq.lwm) == depth, "consumer: lock not back after wait (owner %u recur %u, want %u/%u)",
                          owner_of(Qq.lwm), recur_of(Qq.lwm), me, depth);
                }
                if (ring[1] == 0) {   /* done and drained */
                    for (uint32_t d = 0; d < depth; d++) x.call(sys_lwmutex_unlock, Qq.lwm);
                    break;
                }
                uint32_t v = ring[2 + ring[0]];
                ring[0] = (ring[0] + 1) % QCAP; ring[1]--;
                do_wake(x, Qq.not_full, r);
                for (uint32_t d = 0; d < depth; d++) CHECK(x.call(sys_lwmutex_unlock, Qq.lwm) == 0, "unlock");
                consumed++; sum += v;
                g_progress++;
            }
        });
    }
    for (auto& t : th) t.join();
    long long want_sum = 0;
    for (int qi = 0; qi < NQ; qi++) for (int p = 0; p < NP; p++) for (int i = 0; i < ITEMS; i++)
        want_sum += qi * 1000000 + p * 10000 + i + 1;
    CHECK(consumed.load() == (long long)NQ * NP * ITEMS, "consumed %lld != %d", consumed.load(), NQ * NP * ITEMS);
    CHECK(sum.load() == want_sum, "item checksum %lld != %lld", sum.load(), want_sum);
    for (int qi = 0; qi < NQ; qi++) {
        Ctx x(1);
        x.call(sys_lwcond_destroy, q[qi].not_empty); x.call(sys_lwcond_destroy, q[qi].not_full);
    }
    fprintf(stderr, "  T2 lwcond: %lld items, %lld waits, %lld ETIMEDOUT\n", consumed.load(), waits.load(), tmo_rets.load());
}

/* ---------------------------------------------------------------------------
 * T3: lwcond handshake that does NOT re-check in a loop (the SP Movie Player
 * shape that made the strict waits necessary): one waiter, one signaller,
 * strict call site, untimed. A lost signal hangs (watchdog).
 * -------------------------------------------------------------------------*/
static void t3_handshake(unsigned seed)
{
    g_test_name = "T3 handshake";
    enum { ROUNDS = 2000 };
    uint32_t lwm = galloc(24), cond = galloc(8), flag = galloc(4);
    { Ctx x(1); x.call(sys_lwmutex_create, lwm, 0); x.call(sys_lwcond_create, cond, lwm); }
    uint32_t* f = (uint32_t*)(g_guest_mem + flag);   /* plain, under lwm */
    std::atomic<int> waiting{0};
    std::thread w([&] {
        Ctx x(300);
        for (int i = 0; i < ROUNDS; i++) {
            x.call(sys_lwmutex_lock, lwm, 0);
            *f = 1;
            waiting.store(i + 1);
            int32_t rc = x.call(sys_lwcond_wait, cond, 0, STRICT_LR);   /* waits once, no loop */
            CHECK(rc == 0, "wait rc=0x%08X", (uint32_t)rc);
            CHECK(*f == 2, "woke without the signal (flag %u, round %d)", *f, i);
            *f = 0;
            x.call(sys_lwmutex_unlock, lwm);
            g_progress++;
        }
    });
    std::thread s([&] {
        std::mt19937 r(seed);
        Ctx x(301);
        for (int i = 0; i < ROUNDS; i++) {
            for (;;) {
                x.call(sys_lwmutex_lock, lwm, 0);
                if (*f == 1) break;          /* the waiter has set the flag and dropped the lock in wait */
                x.call(sys_lwmutex_unlock, lwm);
                std::this_thread::yield();
            }
            *f = 2;
            if (r() & 1) x.call(sys_lwcond_signal, cond); else x.call(sys_lwcond_signal_all, cond);
            x.call(sys_lwmutex_unlock, lwm);
        }
    });
    w.join(); s.join();
    fprintf(stderr, "  T3 handshake: %d rounds\n", ROUNDS);
}

/* ---------------------------------------------------------------------------
 * T4: cross-thread unlock (guest code hands an lwmutex to another thread).
 * -------------------------------------------------------------------------*/
static void t4_handoff(unsigned seed)
{
    g_test_name = "T4 handoff";
    enum { ROUNDS = 3000 };
    uint32_t lwm = galloc(24), data = galloc(8);
    { Ctx x(1); x.call(sys_lwmutex_create, lwm, 0); }
    uint32_t* d = (uint32_t*)(g_guest_mem + data);
    std::atomic<int> turn{0};
    std::thread a([&] {
        Ctx x(400);
        for (int i = 0; i < ROUNDS; i++) {
            x.call(sys_lwmutex_lock, lwm, 0);
            d[0]++;
            turn.store(2 * i + 1, std::memory_order_release);   /* B unlocks it for us */
            while (turn.load(std::memory_order_acquire) != 2 * i + 2) std::this_thread::yield();
        }
    });
    std::thread b([&] {
        Ctx x(401);
        for (int i = 0; i < ROUNDS; i++) {
            while (turn.load(std::memory_order_acquire) != 2 * i + 1) std::this_thread::yield();
            CHECK(x.call(sys_lwmutex_unlock, lwm) == 0, "cross unlock");
            x.call(sys_lwmutex_lock, lwm, 0);   /* and take it ourselves */
            d[1]++;
            x.call(sys_lwmutex_unlock, lwm);
            turn.store(2 * i + 2, std::memory_order_release);
            g_progress++;
        }
    });
    a.join(); b.join();
    CHECK(d[0] == ROUNDS && d[1] == ROUNDS, "handoff counts %u %u", d[0], d[1]);
    (void)seed;
    fprintf(stderr, "  T4 handoff: %d rounds\n", ROUNDS);
}

/* ---------------------------------------------------------------------------
 * T5: sys_spinlock_* on a 4-byte guest word with live neighbours.
 * -------------------------------------------------------------------------*/
static void t5_spinlock(unsigned seed)
{
    g_test_name = "T5 spinlock";
    enum { NT = 6, ITERS = 3000 };
    /* words: [0]=lock [1]=neighbour sentinel (another guest variable) [2]=payload */
    uint32_t base = galloc(16);
    uint32_t* w = (uint32_t*)(g_guest_mem + base);
    { Ctx x(1); x.call(sys_spinlock_initialize, base); }
    __atomic_store_n(&w[1], 0xA5A5A5A5u, __ATOMIC_RELAXED);
    std::vector<std::thread> th;
    for (int t = 0; t < NT; t++) th.emplace_back([&, t] {
        std::mt19937 r(seed * 31u + (unsigned)t);
        Ctx x(500 + t);
        for (int i = 0; i < ITERS; i++) {
            if (r() & 1) x.call(sys_spinlock_lock, base);
            else for (unsigned n = 0; x.call(sys_spinlock_trylock, base) != 0; n++)
                if (n > 2000000) { CHECK(0, "trylock never succeeds (lock word 0x%08X, neighbour 0x%08X)", w[0], w[1]); return; }
                else std::this_thread::yield();
            CHECK(vm_read32(base) == 1, "locked word reads %u, want 1 (be32)", vm_read32(base));
            w[2]++;
            x.call(sys_spinlock_unlock, base);
            g_progress++;
        }
    });
    for (auto& t : th) t.join();
    CHECK(w[2] == (uint32_t)NT * ITERS, "spinlock payload %u != %d", w[2], NT * ITERS);
    CHECK(__atomic_load_n(&w[1], __ATOMIC_RELAXED) == 0xA5A5A5A5u, "neighbour word clobbered: 0x%08X",
          __atomic_load_n(&w[1], __ATOMIC_RELAXED));
    fprintf(stderr, "  T5 spinlock: %d threads x %d\n", NT, ITERS);
}

int main(int argc, char** argv)
{
    unsigned seed = argc > 1 ? (unsigned)strtoul(argv[1], nullptr, 0) : 0;
    std::string mode = argc > 2 ? argv[2] : "game";
    const char* only = getenv("LWS_ONLY");   /* e.g. LWS_ONLY=12 runs T1 and T2 */
    g_plain_vm = getenv("LWS_PLAIN_VM") && *getenv("LWS_PLAIN_VM") == '1';
    /* Must be set before the first HLE call: the handlers read them once. */
    setenv("PS3_LWCOND_MAX_MS", "0", 0);
    char lr[16]; snprintf(lr, sizeof lr, "%X", STRICT_LR);
    setenv("PS3_LWCOND_STRICT_LR", lr, 0);
    int strict_mode = 0;
    if (mode == "strict") { setenv("PS3_LWCOND_STRICT", "1", 1); strict_mode = 1; }
    else if (mode == "old") setenv("LWCOND_PER_OBJ", "0", 1);
    else if (mode == "sem") setenv("PS3_LWM_FAST", "0", 1);
    else if (mode != "game") { fprintf(stderr, "unknown mode %s\n", mode.c_str()); return 2; }
    fprintf(stderr, "lwsync_stress seed=%u mode=%s%s\n", seed, mode.c_str(), g_plain_vm ? " (plain vm)" : "");

    std::thread wd(watchdog, 30);
    auto want = [&](char c) { return !only || strchr(only, c); };
    if (want('1')) t1_lwmutex(seed);
    if (want('2')) t2_lwcond(seed, strict_mode);
    if (want('3')) t3_handshake(seed);
    if (want('4')) t4_handoff(seed);
    if (want('5')) t5_spinlock(seed);
    g_test_done = 1;
    wd.join();
    if (g_fail.load()) { fprintf(stderr, "lwsync_stress: %d check(s) FAILED\n", g_fail.load()); return 1; }
    fprintf(stderr, "lwsync_stress: all passed\n");
    return 0;
}
