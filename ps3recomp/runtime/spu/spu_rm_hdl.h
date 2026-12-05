/* spu_merge.py --hdl (Apple): the region-merged twin brackets each lifted call with host_depth stores from a value
 * read once at function entry, instead of ctx->host_depth++ / -- (two load-add-store chains per call; Mac lean
 * profile 12-05: ~3.5 % of the samples of the top merged functions).
 *
 * Why it is the same value: host_depth is only written by the ++/-- brackets of lifted calls (balanced on every
 * host return) and set to 0 / an interrupt frame's depth only on a fresh run (spu_run_with_halt), a halt or stack
 * reset longjmp (spu_halt_jump) or an iret longjmp (spu_drain.c) -- each discards the lifted frames above its
 * landing point or lands in a drain loop whose depth it restores. So inside one invocation of a merged function
 * host_depth is the entry value D before each call and D+1 when the call returns. A local hop (goto) stays in the
 * invocation; every other exit returns. SPU_RM_HDL_VERIFY=1 checks both at every call (old ++/-- kept).
 *
 * spu_hdx: low 32 bits = D, high 32 = 0 (on) or the mode (2 verify, 3 old) -- one local per invocation.
 * g_spu_hdl (spu_channels.c): 1 on (SPU_RM_HDL, default in --hdl builds), 0 old (SPU_RM_HDL=0), 2 verify;
 * SPU_RM_HDL_PHASE=0..5 (PS3_AB bit 0/1/2, takes effect at the next function entry). */
#ifndef SPU_RM_HDL_H
#define SPU_RM_HDL_H
#if defined(__APPLE__)
extern int g_spu_hdl;
void spu_hdl_slow(spu_context* ctx, uint64_t hdx, int out);   /* old ++/-- (+ check in verify mode), out of line */
#  define SPU_HD_DECL                                                                                          \
    const int spu_hdm = __atomic_load_n(&g_spu_hdl, __ATOMIC_RELAXED);                                         \
    const uint64_t spu_hdx = (uint64_t)ctx->host_depth | ((uint64_t)(spu_hdm == 1 ? 0u : spu_hdm == 2 ? 2u : 3u) << 32)
#  define SPU_HD_IN(ctx) do {                                                                                 \
        if (__builtin_expect((spu_hdx >> 32) == 0, 1)) (ctx)->host_depth = (uint32_t)spu_hdx + 1u;           \
        else spu_hdl_slow((ctx), spu_hdx, 0);                                                                  \
    } while (0)
#  define SPU_HD_OUT(ctx) do {                                                                                \
        if (__builtin_expect((spu_hdx >> 32) == 0, 1)) (ctx)->host_depth = (uint32_t)spu_hdx;                \
        else spu_hdl_slow((ctx), spu_hdx, 1);                                                                  \
    } while (0)
#else
#  define SPU_HD_DECL ((void)0)
#  define SPU_HD_IN(ctx) ((ctx)->host_depth++)
#  define SPU_HD_OUT(ctx) ((ctx)->host_depth--)
#endif
#endif
