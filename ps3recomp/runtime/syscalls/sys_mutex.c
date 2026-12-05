/*
 * ps3recomp - Kernel mutex syscalls (implementation)
 */

#include "sys_mutex.h"
#include "../platform/darwin_compat.h"
#include "sys_timer.h"   /* lv2_usec_deadline: sub-ms timed waits */
#include "../memory/vm.h"
#include <string.h>
#include <stdio.h>

/* ---------------------------------------------------------------------------
 * Globals
 * -----------------------------------------------------------------------*/
sys_mutex_info g_sys_mutexes[SYS_MUTEX_MAX];

#ifdef _WIN32
static CRITICAL_SECTION s_mtx_table_lock;
static int              s_mtx_table_lock_init = 0;
#else
static pthread_mutex_t  s_mtx_table_lock = PTHREAD_MUTEX_INITIALIZER;
#endif

static void mtx_table_lock(void)
{
#ifdef _WIN32
    if (!s_mtx_table_lock_init) {
        InitializeCriticalSection(&s_mtx_table_lock);
        s_mtx_table_lock_init = 1;
    }
    EnterCriticalSection(&s_mtx_table_lock);
#else
    pthread_mutex_lock(&s_mtx_table_lock);
#endif
}

static void mtx_table_unlock(void)
{
#ifdef _WIN32
    LeaveCriticalSection(&s_mtx_table_lock);
#else
    pthread_mutex_unlock(&s_mtx_table_lock);
#endif
}

static int mtx_find_free(void)
{
    for (int i = 0; i < SYS_MUTEX_MAX; i++) {
        if (!g_sys_mutexes[i].active)
            return i;
    }
    return -1;
}

#if defined(__APPLE__)
/* MTX_TIMED_WAKE (Apple, 12-05): a timed sys_mutex_lock sleeps until the mutex is released, not in 200 us naps.
 * Darwin has no pthread_mutex_timedlock; darwin_compat.h polls trylock + nanosleep(200 us). Bink Audio and Bink IO
 * wait in timed locks all the time: ~4.9k wake-ups a second on the Mac, in menus and gameplay.
 * Now: each slot has a side lock/cond/generation and a timed-waiter count. A timed waiter counts itself in, then
 * (under the side lock) reads the generation, tries the host mutex and sleeps until the generation moves. Every host
 * release of a guest mutex (sys_mutex_unlock, sys_cond_wait's release) goes through sys_mutex_host_unlock: unlock,
 * full fence, and only when a timed waiter is counted, bump + broadcast under the side lock. Dekker on (waiter count,
 * host lock word) with seq_cst fences on both sides: either the waiter's trylock sees the release or the releaser sees
 * the count, so no wake is lost. Exact: same lock contract and the same CLOCK_REALTIME deadline; only the wait between
 * tries changes (to "until released"); the last 10 ms before a deadline still poll, as the timer leeway of a condvar
 * timeout is larger than nanosleep's. A wait is still capped at 20 ms as a safety net; a cap timeout after which the
 * trylock succeeds with no generation change is a missed wake: MTX_TIMED_WAKE_VERIFY=1 logs
 * "[mtx] MTX_TIMED_WAKE_VERIFY: N waits, M missed" every 4096 waits and must log M = 0.
 * MTX_TIMED_WAKE=0 old poll (read at first use), MTX_TIMED_WAKE_PHASE=0|1 (PS3_AB phase parity). */
#include <stdlib.h>
typedef struct { int waiters; unsigned gen; pthread_mutex_t m; pthread_cond_t c; } mtx_tw;
static mtx_tw s_tw[SYS_MUTEX_MAX];
static pthread_once_t s_tw_once = PTHREAD_ONCE_INIT;
static int s_tw_on = -1, s_tw_phase = -1, s_tw_verify, s_tw_cur, s_tw_last_phase = -1;
static unsigned long long s_tw_waits, s_tw_missed;
static void mtx_tw_init(void)
{
    for (int i = 0; i < SYS_MUTEX_MAX; i++) { pthread_mutex_init(&s_tw[i].m, NULL); pthread_cond_init(&s_tw[i].c, NULL); }
    const char* e = getenv("MTX_TIMED_WAKE");
    const char* p = getenv("MTX_TIMED_WAKE_PHASE");
    const char* v = getenv("MTX_TIMED_WAKE_VERIFY");
    int on = !(e && *e == '0');
    s_tw_phase = (on && p && (*p == '0' || *p == '1')) ? *p - '0' : -1;
    s_tw_verify = v && *v == '1';
    const int lp = __atomic_load_n(&s_tw_last_phase, __ATOMIC_RELAXED);
    __atomic_store_n(&s_tw_cur, (s_tw_phase >= 0 && lp >= 0) ? (lp & 1) == s_tw_phase : on, __ATOMIC_RELAXED);
    fprintf(stderr, "[mtx] timed sys_mutex_lock wakes on release (MTX_TIMED_WAKE): %s%s%s\n",
            on ? "on" : "off (MTX_TIMED_WAKE=0)", s_tw_phase >= 0 ? (s_tw_phase ? ", phase 1" : ", phase 0") : "",
            s_tw_verify ? ", verify" : "");
    __atomic_store_n(&s_tw_on, on, __ATOMIC_RELEASE);
}
void sys_mutex_ab_phase(int phase)
{
    __atomic_store_n(&s_tw_last_phase, phase, __ATOMIC_RELAXED);
    if (__atomic_load_n(&s_tw_on, __ATOMIC_ACQUIRE) == 1 && s_tw_phase >= 0)
        __atomic_store_n(&s_tw_cur, (phase & 1) == s_tw_phase, __ATOMIC_RELAXED);
}
/* Release one host level of a guest mutex and wake timed waiters (all host releases go through here). */
void sys_mutex_host_unlock(sys_mutex_info* m)
{
    pthread_mutex_unlock(&m->mtx);
    __atomic_thread_fence(__ATOMIC_SEQ_CST);   /* the release before the reads below (Dekker with the waiter) */
    if (__atomic_load_n(&s_tw_on, __ATOMIC_ACQUIRE) != 1) return;   /* off, or no timed wait has run yet */
    mtx_tw* tw = &s_tw[m - g_sys_mutexes];
    if (__atomic_load_n(&tw->waiters, __ATOMIC_RELAXED) == 0) return;
    pthread_mutex_lock(&tw->m);
    tw->gen++;
    pthread_cond_broadcast(&tw->c);
    pthread_mutex_unlock(&tw->m);
}
#define MTX_TW_MARGIN_NS 10000000L   /* < 1 s */
static int mtx_rt_after(const struct timespec* a, const struct timespec* b)
{ return a->tv_sec != b->tv_sec ? a->tv_sec > b->tv_sec : a->tv_nsec >= b->tv_nsec; }
/* Timed host lock: 0, ETIMEDOUT, or a trylock error, like pthread_mutex_timedlock. */
static int mtx_timed_lock(sys_mutex_info* m, const struct timespec* abs)
{
    pthread_once(&s_tw_once, mtx_tw_init);
    int rc = pthread_mutex_trylock(&m->mtx);
    if (rc != EBUSY) return rc;
    if (!__atomic_load_n(&s_tw_cur, __ATOMIC_RELAXED)) return pthread_mutex_timedlock(&m->mtx, abs);   /* old poll */
    mtx_tw* tw = &s_tw[m - g_sys_mutexes];
    __atomic_fetch_add(&tw->waiters, 1, __ATOMIC_SEQ_CST);
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    pthread_mutex_lock(&tw->m);
    for (;;) {
        const unsigned g = tw->gen;
        rc = pthread_mutex_trylock(&m->mtx);
        if (rc != EBUSY) break;
        struct timespec now; clock_gettime(CLOCK_REALTIME, &now);
        if (mtx_rt_after(&now, abs)) { rc = ETIMEDOUT; break; }
        /* Last 10 ms before the deadline: the old 200 us poll, so a timeout lands as close to its deadline as
         * before (Darwin's timer leeway wakes a condvar timeout 3-10 ms late on a busy Mac; nanosleep less). */
        struct timespec soon = now;
        soon.tv_nsec += MTX_TW_MARGIN_NS;
        if (soon.tv_nsec >= 1000000000L) { soon.tv_sec++; soon.tv_nsec -= 1000000000L; }
        if (mtx_rt_after(&soon, abs)) {
            pthread_mutex_unlock(&tw->m);
            ps3__poll_sleep();
            pthread_mutex_lock(&tw->m);
            continue;
        }
        struct timespec cap = now, end = *abs;
        cap.tv_nsec += 20000000L;
        if (cap.tv_nsec >= 1000000000L) { cap.tv_sec++; cap.tv_nsec -= 1000000000L; }
        end.tv_nsec -= MTX_TW_MARGIN_NS;
        if (end.tv_nsec < 0) { end.tv_sec--; end.tv_nsec += 1000000000L; }
        const struct timespec* until = mtx_rt_after(&cap, &end) ? &end : &cap;
        int capped = 0;
        while (tw->gen == g) {
            if (pthread_cond_timedwait(&tw->c, &tw->m, until) == ETIMEDOUT) { capped = (until == &cap); break; }
        }
        if (s_tw_verify) {
            const unsigned long long n = __atomic_add_fetch(&s_tw_waits, 1, __ATOMIC_RELAXED);
            if (capped && tw->gen == g && pthread_mutex_trylock(&m->mtx) == 0) {
                const unsigned long long d = __atomic_add_fetch(&s_tw_missed, 1, __ATOMIC_RELAXED);
                if (d <= 8) fprintf(stderr, "[mtx] MTX_TIMED_WAKE_VERIFY missed wake: mutex %d\n", (int)(m - g_sys_mutexes) + 1);
                rc = 0; break;
            }
            if ((n & 4095) == 0)
                fprintf(stderr, "[mtx] MTX_TIMED_WAKE_VERIFY: %llu waits, %llu missed\n", n,
                        __atomic_load_n(&s_tw_missed, __ATOMIC_RELAXED));
        }
    }
    pthread_mutex_unlock(&tw->m);
    __atomic_fetch_sub(&tw->waiters, 1, __ATOMIC_SEQ_CST);
    return rc;
}
#endif

/* Byteswap helper for writing u32 to guest memory */
static void write_be32(uint32_t addr, uint32_t val)
{
    uint32_t* p = (uint32_t*)vm_to_host(addr);
#if __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__ || defined(_WIN32)
    val = ((val >> 24) & 0xFF) | ((val >> 8) & 0xFF00) |
          ((val <<  8) & 0xFF0000) | ((val << 24) & 0xFF000000u);
#endif
    *p = val;
}

/* ---------------------------------------------------------------------------
 * sys_mutex_create
 *
 * r3 = pointer to receive mutex ID (u32*)
 * r4 = pointer to attribute struct
 * -----------------------------------------------------------------------*/
int64_t sys_mutex_create(ppu_context* ctx)
{
    uint32_t id_out_addr = LV2_ARG_PTR(ctx, 0);
    uint32_t attr_addr   = LV2_ARG_PTR(ctx, 1);

    mtx_table_lock();

    int slot = mtx_find_free();
    if (slot < 0) {
        mtx_table_unlock();
        return (int64_t)(int32_t)CELL_EAGAIN;
    }

    sys_mutex_info* m = &g_sys_mutexes[slot];
    memset(m, 0, sizeof(*m));
    m->active = 1;

    /* Read attributes from guest memory */
    if (attr_addr != 0) {
        uint8_t* attr_raw = (uint8_t*)vm_to_host(attr_addr);
        /* protocol is at offset 0 (u32 BE) */
        uint32_t proto_be;
        memcpy(&proto_be, attr_raw + 0, 4);
#if __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__ || defined(_WIN32)
        proto_be = ((proto_be >> 24) & 0xFF) | ((proto_be >> 8) & 0xFF00) |
                   ((proto_be << 8) & 0xFF0000) | ((proto_be << 24) & 0xFF000000u);
#endif
        m->protocol = proto_be;

        /* recursive flag at offset 4 (u32 BE) */
        uint32_t rec_be;
        memcpy(&rec_be, attr_raw + 4, 4);
#if __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__ || defined(_WIN32)
        rec_be = ((rec_be >> 24) & 0xFF) | ((rec_be >> 8) & 0xFF00) |
                 ((rec_be << 8) & 0xFF0000) | ((rec_be << 24) & 0xFF000000u);
#endif
        m->recursive = (rec_be == SYS_SYNC_RECURSIVE) ? 1 : 0;

        /* name at offset 24 */
        memcpy(m->name, attr_raw + 24, 8);
    }

    /* Initialize host mutex */
#ifdef _WIN32
    InitializeCriticalSection(&m->cs);
    m->wait_handle = CreateEventA(NULL, FALSE, TRUE, NULL);
#else
    {
        pthread_mutexattr_t mattr;
        pthread_mutexattr_init(&mattr);
        if (m->recursive) {
            pthread_mutexattr_settype(&mattr, PTHREAD_MUTEX_RECURSIVE);
        } else {
            pthread_mutexattr_settype(&mattr, PTHREAD_MUTEX_ERRORCHECK);
        }
        pthread_mutex_init(&m->mtx, &mattr);
        pthread_mutexattr_destroy(&mattr);
    }
#endif

    /* Write mutex ID (slot + 1) to guest */
    uint32_t mutex_id = (uint32_t)(slot + 1);
    if (id_out_addr != 0) {
        write_be32(id_out_addr, mutex_id);
    }

    mtx_table_unlock();
    return CELL_OK;
}

/* ---------------------------------------------------------------------------
 * sys_mutex_destroy
 *
 * r3 = mutex_id
 * -----------------------------------------------------------------------*/
int64_t sys_mutex_destroy(ppu_context* ctx)
{
    uint32_t mutex_id = LV2_ARG_U32(ctx, 0);

    if (mutex_id == 0 || mutex_id > SYS_MUTEX_MAX)
        return (int64_t)(int32_t)CELL_ESRCH;

    mtx_table_lock();

    sys_mutex_info* m = &g_sys_mutexes[mutex_id - 1];
    if (!m->active) {
        mtx_table_unlock();
        return (int64_t)(int32_t)CELL_ESRCH;
    }

#ifdef _WIN32
    DeleteCriticalSection(&m->cs);
    if (m->wait_handle) CloseHandle(m->wait_handle);
#else
    pthread_mutex_destroy(&m->mtx);
#endif

    m->active = 0;
    mtx_table_unlock();
    return CELL_OK;
}

/* ---------------------------------------------------------------------------
 * sys_mutex_lock
 *
 * r3 = mutex_id
 * r4 = timeout_usec (0 = infinite)
 * -----------------------------------------------------------------------*/
int64_t sys_mutex_lock(ppu_context* ctx)
{
    uint32_t mutex_id    = LV2_ARG_U32(ctx, 0);
    uint64_t timeout_us  = LV2_ARG_U64(ctx, 1);
    if (mutex_id == 0 || mutex_id > SYS_MUTEX_MAX)
        return (int64_t)(int32_t)CELL_ESRCH;

    sys_mutex_info* m = &g_sys_mutexes[mutex_id - 1];
    if (!m->active)
        return (int64_t)(int32_t)CELL_ESRCH;

    uint64_t caller_tid = ctx->thread_id;

    /* Check for deadlock on non-recursive mutex */
    if (!m->recursive && LV2_PEEK(m->owner_tid) == caller_tid && LV2_PEEK(m->lock_count) > 0) {
        return (int64_t)(int32_t)CELL_EDEADLK;
    }

#ifdef _WIN32
    if (timeout_us == 0) {
        /* Infinite wait */
        EnterCriticalSection(&m->cs);
    } else {
        /* Timed lock via TryEnterCriticalSection to a QPC deadline. The old
         * GetTickCount/Sleep(1) loop measured elapsed time in ~15.6 ms ticks
         * and slept a full tick per retry, overshooting sub-ms timeouts by
         * orders of magnitude. Yield (not Sleep) for sub-ms timeouts so the
         * holder can run; Sleep(1) only for waits long enough to absorb it.
         * Safe to poll: TryEnterCriticalSection's success IS the atomic
         * acquire, so there's no separate signal to miss between polls. */
        int64_t deadline = lv2_usec_deadline(timeout_us);
        while (!TryEnterCriticalSection(&m->cs)) {
            if (lv2_deadline_passed(deadline)) {
                return (int64_t)(int32_t)CELL_ETIMEDOUT;
            }
            if (timeout_us < 1000) SwitchToThread();
            else                   Sleep(1);
        }
    }
#else
    if (timeout_us == 0) {
        pthread_mutex_lock(&m->mtx);
    } else {
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        ts.tv_sec  += (time_t)(timeout_us / 1000000);
        ts.tv_nsec += (long)((timeout_us % 1000000) * 1000);
        if (ts.tv_nsec >= 1000000000L) {
            ts.tv_sec++;
            ts.tv_nsec -= 1000000000L;
        }
#if defined(__APPLE__)
        int rc = mtx_timed_lock(m, &ts);
#else
        int rc = pthread_mutex_timedlock(&m->mtx, &ts);
#endif
        if (rc == ETIMEDOUT) {
            return (int64_t)(int32_t)CELL_ETIMEDOUT;
        }
    }
#endif

    LV2_POKE(m->owner_tid, caller_tid);
    LV2_POKE(m->lock_count, m->lock_count + 1);
    return CELL_OK;
}

/* ---------------------------------------------------------------------------
 * sys_mutex_trylock
 *
 * r3 = mutex_id
 * -----------------------------------------------------------------------*/
int64_t sys_mutex_trylock(ppu_context* ctx)
{
    uint32_t mutex_id = LV2_ARG_U32(ctx, 0);

    if (mutex_id == 0 || mutex_id > SYS_MUTEX_MAX)
        return (int64_t)(int32_t)CELL_ESRCH;

    sys_mutex_info* m = &g_sys_mutexes[mutex_id - 1];
    if (!m->active)
        return (int64_t)(int32_t)CELL_ESRCH;

    uint64_t caller_tid = ctx->thread_id;

    /* Recursive re-entry. MUST still acquire the host primitive: unlock
     * calls LeaveCriticalSection unconditionally per guest unlock, so every
     * guest lock (including a recursive re-entry) must Enter exactly once
     * or the Enter/Leave pairing breaks: the paired unlock releases the CS
     * while the guest logically still holds the mutex, and the final
     * unlock calls Leave on a non-held CS (undefined behavior, corrupts
     * the CS and causes random forever-blocks on later Enters).
     * EnterCriticalSection by the current owner is itself recursive and
     * never blocks, so this is safe and cheap. */
    if (m->recursive && LV2_PEEK(m->owner_tid) == caller_tid && LV2_PEEK(m->lock_count) > 0) {
#ifdef _WIN32
        EnterCriticalSection(&m->cs);
#else
        /* Same reasoning, and it applies here: create() gives a recursive
         * guest mutex a PTHREAD_MUTEX_RECURSIVE host mutex, so the owner
         * re-locking it bumps the host recursion count and never blocks.
         * The comment this replaces claimed the host mutex was the default
         * non-recursive kind and skipped the lock, which left one host
         * acquisition behind two guest ones: the first guest unlock then
         * dropped the host mutex entirely and another thread could enter
         * while the guest still believed it held the mutex. */
        pthread_mutex_lock(&m->mtx);
#endif
        LV2_POKE(m->lock_count, m->lock_count + 1);
        return CELL_OK;
    }

#ifdef _WIN32
    if (!TryEnterCriticalSection(&m->cs)) {
        return (int64_t)(int32_t)CELL_EBUSY;
    }
#else
    int rc = pthread_mutex_trylock(&m->mtx);
    if (rc != 0) {
        return (int64_t)(int32_t)CELL_EBUSY;
    }
#endif

    LV2_POKE(m->owner_tid, caller_tid);
    LV2_POKE(m->lock_count, m->lock_count + 1);
    return CELL_OK;
}

/* ---------------------------------------------------------------------------
 * sys_mutex_unlock
 *
 * r3 = mutex_id
 * -----------------------------------------------------------------------*/
int64_t sys_mutex_unlock(ppu_context* ctx)
{
    uint32_t mutex_id = LV2_ARG_U32(ctx, 0);

    if (mutex_id == 0 || mutex_id > SYS_MUTEX_MAX)
        return (int64_t)(int32_t)CELL_ESRCH;

    sys_mutex_info* m = &g_sys_mutexes[mutex_id - 1];
    if (!m->active)
        return (int64_t)(int32_t)CELL_ESRCH;

    uint64_t caller_tid = ctx->thread_id;

    if (LV2_PEEK(m->owner_tid) != caller_tid) {
        /* Real lv2 returns EPERM for a non-owner unlock (RPCS3
         * sys_mutex.h's lv2_mutex::try_unlock, oracle, no code copied:
         * "if (it.owner != cpu.id) return CELL_EPERM;"), not a made up
         * CELL_EMUTEX_NOT_OWNED code that guest branches on this
         * contract would never match. */
        return (int64_t)(int32_t)CELL_EPERM;
    }

    LV2_POKE(m->lock_count, m->lock_count - 1);
    if (m->lock_count == 0) {
        LV2_POKE(m->owner_tid, 0);
    }

#ifdef _WIN32
    LeaveCriticalSection(&m->cs);
#elif defined(__APPLE__)
    sys_mutex_host_unlock(m);   /* + MTX_TIMED_WAKE */
#else
    pthread_mutex_unlock(&m->mtx);
#endif

    return CELL_OK;
}

/* ---------------------------------------------------------------------------
 * Registration
 * -----------------------------------------------------------------------*/
void sys_mutex_init(lv2_syscall_table* tbl)
{
    memset(g_sys_mutexes, 0, sizeof(g_sys_mutexes));

#ifdef _WIN32
    if (!s_mtx_table_lock_init) {
        InitializeCriticalSection(&s_mtx_table_lock);
        s_mtx_table_lock_init = 1;
    }
#endif

    lv2_syscall_register(tbl, SYS_MUTEX_CREATE,  sys_mutex_create);
    lv2_syscall_register(tbl, SYS_MUTEX_DESTROY, sys_mutex_destroy);
    lv2_syscall_register(tbl, SYS_MUTEX_LOCK,    sys_mutex_lock);
    lv2_syscall_register(tbl, SYS_MUTEX_TRYLOCK, sys_mutex_trylock);
    lv2_syscall_register(tbl, SYS_MUTEX_UNLOCK,  sys_mutex_unlock);
}
