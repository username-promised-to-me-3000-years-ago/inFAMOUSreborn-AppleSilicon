/*
 * host_clock.h -- the runtime's host monotonic clock (POSIX builds only).
 *
 * ps3_host_mono_ns(): nanoseconds since an arbitrary start.
 *
 * Apple: CLOCK_MONOTONIC_RAW through clock_gettime_nsec_np() (mach_continuous_time()
 * in ns; counts through sleep, like CLOCK_MONOTONIC): about 10 ns a read on an
 * M-series Mac. CLOCK_MONOTONIC on Apple is gettimeofday() minus the boot time:
 * 21-24 ns, 1 us steps, NTP-slewed. Profile 2026-12-04: it was 9 % of the busiest
 * SPURS kernel thread (QueryPerformanceCounter shim + SPU decrementer).
 * (Scaling mach_continuous_time() by hand measured no faster: the counter read
 * itself is most of the cost.)
 *
 * The two clocks are seconds apart and drift apart by a few ppm, so on Apple
 * every monotonic read of the runtime goes through here: the QPC/GetTickCount
 * shims, the Win32 wait and timer shims, the guest clocks (timebase, system
 * time, SPU decrementer, cellGcm times), the save-state clock. Do not add a
 * direct clock_gettime(CLOCK_MONOTONIC) on Apple.
 *
 * MONO_RAW=0 = CLOCK_MONOTONIC as before. Read once per translation unit at its
 * first clock read, so set it at start only (no _PHASE switch: a switch in the
 * middle of a run would move every clock by seconds).
 *
 * Other POSIX systems: CLOCK_MONOTONIC, as before.
 *
 * Windows: only ps3_host_mono_ts, for platform-neutral files such as
 * rsx_draw_engine.c (its frame-trace timer called clock_gettime, which the
 * Windows CRT lacks). It is timespec_get(TIME_UTC): wall time, fine for a
 * seconds-since-start trigger. Windows code keeps using QueryPerformanceCounter.
 */
#ifndef PS3_HOST_CLOCK_H
#define PS3_HOST_CLOCK_H

#if !defined(_WIN32)
#include <stdint.h>
#include <time.h>
#if defined(__APPLE__)
#include <stdlib.h>
#endif

static inline uint64_t ps3_host_mono_ns(void)
{
#if defined(__APPLE__)
    /* 0 = not read yet, 1 = CLOCK_MONOTONIC (MONO_RAW=0), 2 = CLOCK_MONOTONIC_RAW. */
    static int s_mode;
    int mode = __atomic_load_n(&s_mode, __ATOMIC_RELAXED);
    if (__builtin_expect(mode == 0, 0)) {
        const char* e = getenv("MONO_RAW");
        mode = (e && e[0] == '0' && e[1] == 0) ? 1 : 2;
        __atomic_store_n(&s_mode, mode, __ATOMIC_RELAXED);
    }
    if (__builtin_expect(mode == 2, 1)) return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
#endif
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

/* Drop-in for clock_gettime(CLOCK_MONOTONIC, ts). */
static inline void ps3_host_mono_ts(struct timespec* ts)
{
#if defined(__APPLE__)
    const uint64_t ns = ps3_host_mono_ns();
    ts->tv_sec = (time_t)(ns / 1000000000ull);
    ts->tv_nsec = (long)(ns % 1000000000ull);
#else
    clock_gettime(CLOCK_MONOTONIC, ts);
#endif
}
#else /* _WIN32 */
#include <time.h>

static inline void ps3_host_mono_ts(struct timespec* ts)
{
    timespec_get(ts, TIME_UTC);
}
#endif /* _WIN32 */

#endif /* PS3_HOST_CLOCK_H */
