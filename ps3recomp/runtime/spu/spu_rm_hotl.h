/* spu_merge.py --hotl (Apple arm64): the region-merged twin keeps this thread's SPU hot block pointer in a local
 * per function invocation (spu_hl, filled at the first call return) instead of looking it up after every lifted
 * call (spu_drain_call_inl: g_spu_hot_key load + test, TPIDRRO_EL0 read, TSD slot load + test; Mac lean profile
 * 12-05: the mrs alone ~4 % of the samples of the top merged functions). A thread's block never moves and a
 * function invocation never changes thread, so the same storage is read: same tests, same values.
 * g_spu_hotl (spu_channels.c): 1 on (SPU_RM_HOTL, default), 0 the old per-call lookup (SPU_RM_HOTL=0,
 * SPU_RM_HOTL_PHASE=0|1: takes effect at the next function entry). */
#ifndef SPU_RM_HOTL_H
#define SPU_RM_HOTL_H
#if defined(SPU_HOT_FAST) && !defined(SPU_DRAIN_IMPL) && !defined(SPU_DRAIN_CALL_OUTLINE) && !defined(SPU_DRAIN_INL_OLD)
extern int g_spu_hotl;
#  define SPU_HL_DECL const spu_hot_tls* spu_hl = 0
static inline __attribute__((always_inline)) void spu_drain_call_hl(spu_context* ctx, uint32_t return_pc,
                                                                    const spu_hot_tls** hlp)
{
    const spu_hot_tls* h = *hlp;
    if (__builtin_expect(h == 0, 0)) {
        if (!(g_spu_hotl > 0 && g_spu_drain_fastret_pub > 0)) { spu_drain_call_inl(ctx, return_pc); return; }
        h = *hlp = spu_hot();
    }
    if (__builtin_expect(!h->tramp && ((ctx->pc ^ return_pc) & SPU_LS_MASK) == 0 && !ctx->irq_frame &&
                         ctx->host_depth + 64u < g_spu_depth_lim && h->irq_live_n == 0, 1)) {
        ctx->drain_ret_pc = 0;
        return;
    }
    (spu_drain_call)(ctx, return_pc);
}
#  define SPU_DRAIN_CALL_HL(c, r) spu_drain_call_hl((c), (r), &spu_hl)
#else
#  define SPU_HL_DECL ((void)0)
#  define SPU_DRAIN_CALL_HL(c, r) spu_drain_call((c), (r))
#endif
#endif
