/* spu_merge.py --dwb (Apple): write-backs of SPU registers that are dead at the hop / exit / call target are left
 * out (spu_dwb.py: guest register liveness over the module's plain lifted code). A merged function that loses at
 * least one store has two more bodies beside it:
 *   F_dwb   the dead stores gone
 *   F_dwbv  the dead stores write a poison value (tagged with where it was written), and at entry every register
 *           live there by the summary pass (read before written, not across a return) is checked for the poison:
 *           a register the analysis wrongly called dead shows up as "differ". Registers that only the site pass
 *           (live across a return, a union over all call sites) calls live are logged apart as "ctx": a caller
 *           whose own continuation does not need them leaves them out, which is right.
 * F itself keeps its old body and starts with SPU_DWB_ENTRY, which picks the body by g_spu_dwb (spu_channels.c):
 *   1 = F_dwb (SPU_RM_DWB, default on in --dwb builds)
 *   0 = old body (SPU_RM_DWB=0; SPU_RM_DWB_PHASE=0..5: PS3_AB bit 0/1/2, takes effect at the next function entry)
 *   2 = F_dwbv (SPU_RM_DWB_VERIFY=1; logs "[SPU] rm dead write-back verify: N checked, M differ")
 * The bodies mix freely between invocations: each leaves ctx->gpr right for every live register. */
#ifndef SPU_RM_DWB_H
#define SPU_RM_DWB_H
#if defined(__APPLE__)
extern int g_spu_dwb;
void spu_dwb_check(spu_context* ctx, uint32_t fn, uint64_t live_lo, uint64_t live_hi, uint64_t ctx_lo, uint64_t ctx_hi);
#  define SPU_DWB_ENTRY(F1, F2) do {                                                                          \
        const int _spu_dw = __atomic_load_n(&g_spu_dwb, __ATOMIC_RELAXED);                                   \
        if (__builtin_expect(_spu_dw == 1, 1)) { __attribute__((musttail)) return F1(ctx); }                  \
        if (__builtin_expect(_spu_dw == 2, 0)) { __attribute__((musttail)) return F2(ctx); }                  \
    } while (0)
#  define SPU_DWB_CHECK(ctx, fn, lo, hi, xlo, xhi) spu_dwb_check((ctx), (fn), (lo), (hi), (xlo), (xhi))
/* tag = function << 24 | kind (1 hop, 2 exit, 3 call) << 20 | target (call: the callee) */
#  define SPU_DWB_POISON(tag) ((u128){ ._u64 = { 0xA5A5A5A5A5A5A5A5ull, 0xA5A5000000000000ull | (tag) } })
#else
#  define SPU_DWB_ENTRY(F1, F2) ((void)0)
#  define SPU_DWB_CHECK(ctx, fn, lo, hi, xlo, xhi) ((void)0)
#  define SPU_DWB_POISON(tag) ((u128){ ._u64 = { 0, 0 } })
#endif
#endif
