/* spu_hopk.py (Apple, spu_merge.py --hopk): write-backs of the region-merged twin that are dead on a local hop
 * (the hop's target assigns the register again before anything can read ctx->gpr) sit inside SPU_HOPK(...).
 * g_spu_hopk (spu_channels.c, set once before any merged code runs):
 *   1 = skip them (SPU_RM_HOPK, default on)
 *   0 = store them, as before (SPU_RM_HOPK=0, or the even/odd PS3_AB phases with SPU_RM_HOPK_PHASE=0|1)
 *   2 = store a poison value instead (SPU_RM_HOPK_VERIFY=1): a reader the analysis missed sees garbage.
 * The trampoline path (hop gate failed) always stores them. */
#ifndef SPU_RM_HOPK_H
#define SPU_RM_HOPK_H
#if defined(__APPLE__)
extern int g_spu_hopk;
#  define SPU_HOPK(...) do { if (__builtin_expect(g_spu_hopk != 1, 0)) { __VA_ARGS__ } } while (0)
#  define SPU_HOPK_V(r) (__builtin_expect(g_spu_hopk == 2, 0) ? \
        ({ __typeof__(r) _hk; __builtin_memset(&_hk, 0xA5, sizeof _hk); _hk; }) : (r))
#else
#  define SPU_HOPK(...) do { __VA_ARGS__ } while (0)
#  define SPU_HOPK_V(r) (r)
#endif
#endif
