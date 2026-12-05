#!/usr/bin/env python3
"""spu_ewb.py -- early write-back for region-merged SPU code (spu_merge.py --ewb, Apple, opt-in).

The regcache writes a dirty SPU register back (ctx->gpr[K] = rK;) at the next flush point:
a hop, an exit, a call. When the value was made long before, it has to live in a host
register (or a stack slot: spill + reload) until then, only to be stored.

This pass works on the final region-merged text (after the hot-local and lean dead write-back
passes, so it sees exactly the stores that stay). For a pure definition  rK = ...;  it adds
ctx->gpr[K] = rK;  right after it when
  * on EVERY path from there a kept store of K comes before any redefinition of rK, any
    impure line and any exit (store-anticipated: no path gets a store it did not have), and
  * every store of K that such a definition reaches becomes redundant: on every path into it
    ctx->gpr[K] already holds rK (forward must-analysis); those stores are removed.
A definition whose stores cannot all go is left alone (the early store would be extra work).

Exact: only pure code (register ops, LS accesses, local gotos) lies between the new store and
the old one, and LS never overlaps ctx->gpr, so nothing reads ctx->gpr[K] in between; every
store removed writes the value ctx->gpr[K] already holds on all paths.

verify=True (--ewb-verify): each removed store becomes a check that ctx->gpr[K] == rK
(logs "[ewb] <module>: N checked, M differ" at powers of two and at each of the first differs).
"""
import re

FDEF = re.compile(r'^void (\w+)_rm_spu_func_\w+\(spu_context\* ctx\) \{$')
FPROTO = re.compile(r'^void \w+_rm_spu_func_\w+\(spu_context\* ctx\);$')
ST1 = re.compile(r'ctx->gpr\[(\d+)\] = r(\d+);')
WBL = re.compile(r'^(\s*)((?:ctx->gpr\[(\d+)\] = r\3;\s*)+)$')
DEF = re.compile(r'^\s*r(\d+) = (.*);\s*$')
DECL = re.compile(r'^\s*u128 ((?:r\d+ = ctx->gpr\[\d+\](?:, )?)+);\s*$')
RLX = re.compile(r'^\s*((?:r(\d+) = ctx->gpr\[\2\]; )+)(?:spu_rc_ls = ctx->ls;)?\s*$')
LD1 = re.compile(r'r(\d+) = ctx->gpr\[(\d+)\]')
LABEL = re.compile(r'^\s*(\w+):\s*;?\s*$')
GOTO_U = re.compile(r'^\s*goto (\w+);\s*$')
GOTO_C = re.compile(r'^\s*if \((.*)\) goto (\w+);\s*$')
GOTO_ANY = re.compile(r'\bgoto (\w+);')
HOPC = re.compile(r'^SPU_HOP_LOCAL\(ctx, 0x[0-9A-Fa-f]+u?\)$')
NORET = re.compile(r'\breturn\b|\bSPU_RET\b|\bSPU_RET_REG\b|\bSPU_XFER\b')
NOPS = ('', ';', '/* nop */;', '/* branch hint (ignored) */;', 'SPU_HL_DECL;', 'spu_rc_ls = ctx->ls;')


def _pure_expr(e):
    """Right side of rK = ...: register ops and LS reads only."""
    t = e.replace('spu_ls_read128(ctx,', '')
    return not re.search(r'\bctx\b|\breturn\b|\bextern\b|g_spu_|\bSPU_|\bgoto\b|[{};]', t)


def _pure_cond(c):
    return not re.search(r'\bctx\b|g_spu_|\bSPU_|[{};]', c)


def _split_if(s):
    st = s.lstrip()
    if not st.startswith('if ('): return None
    dep = 0
    for j in range(3, len(st)):
        if st[j] == '(': dep += 1
        elif st[j] == ')':
            dep -= 1
            if dep == 0: break
    else: return None
    cond = st[4:j]; rest = st[j + 1:].rstrip()
    if not (rest.startswith(' {') and rest.endswith('}')): return None
    return cond, rest[2:-1]


def _bits(ks):
    b = 0
    for k in ks: b |= 1 << k
    return b


ALL = (1 << 128) - 1

# line kinds
K_NOP, K_LABEL, K_GOTO, K_COND, K_DEF, K_LOAD, K_WB, K_CEXIT, K_EXIT, K_X = range(10)


def _classify(s):
    st = s.strip()
    if st.startswith('#'): raise ValueError('ewb: preprocessor line in merged function: ' + st)
    if st in NOPS or st.startswith('uint8_t* spu_rc_ls = ctx->ls;'): return (K_NOP,)
    if st.startswith('spu_ls_write128(ctx,') and st.endswith(');') and 'ctx->gpr' not in st \
            and _pure_expr(st[len('spu_ls_write128(ctx,'):-2]):
        return (K_NOP,)
    m = LABEL.match(s)
    if m: return (K_LABEL, m.group(1))
    m = GOTO_U.match(s)
    if m: return (K_GOTO, m.group(1))
    m = GOTO_C.match(s)
    if m and (_pure_cond(m.group(1)) or HOPC.match(m.group(1))): return (K_COND, m.group(2))
    m = WBL.match(s)
    if m: return (K_WB, _bits(int(k) for k, _ in ST1.findall(m.group(2))))
    m = DECL.match(s)
    if m: return (K_LOAD, _bits(int(a) for a, b in LD1.findall(m.group(1)) if a == b))
    m = RLX.match(s)
    if m: return (K_LOAD, _bits(int(a) for a, b in LD1.findall(m.group(1))))
    m = DEF.match(s)
    if m and 'ctx->gpr' not in m.group(2) and _pure_expr(m.group(2)): return (K_DEF, int(m.group(1)))
    sp = _split_if(s)
    if sp and _pure_cond(sp[0]):
        body = sp[1].strip()
        ks = []
        while True:
            mm = re.match(r'ctx->gpr\[(\d+)\] = r(\d+);\s*', body)
            if not mm or mm.group(1) != mm.group(2): break
            ks.append(int(mm.group(1))); body = body[mm.end():]
        if 'ctx->gpr' not in body and 'goto' not in body and NORET.search(body):
            return (K_CEXIT, _bits(ks))
    if 'SPU_IBF' in st:     # SPU_IBF_SITE / SPU_IBF_RETSELF jump to spu_ibf_top inside the macro
        return (K_X, GOTO_ANY.findall(s) + ['spu_ibf_top'])
    if 'goto' not in st and 'ctx->gpr' not in st and not st.startswith('if') and NORET.search(st) \
            and st.rstrip().endswith(('return;', '}', 'SPU_RET(ctx);')):
        return (K_EXIT,)
    return (K_X, GOTO_ANY.findall(s))


def _func(lines, stats):
    """lines: body lines between '{' and '}'. Returns (new lines, inserted, removed)."""
    n = len(lines)
    kinds = [_classify(s) for s in lines]
    lab = {}
    for i, k in enumerate(kinds):
        if k[0] == K_LABEL: lab[k[1]] = i
    succ = [[] for _ in range(n)]
    for i, k in enumerate(kinds):
        t = k[0]
        nx = [i + 1] if i + 1 < n else []
        if t == K_GOTO: succ[i] = [lab[k[1]]]
        elif t == K_COND: succ[i] = nx + [lab[k[1]]]
        elif t == K_EXIT: succ[i] = []
        elif t == K_X:   # KeyError = a label this pass cannot see (spu_ibf_top only exists where a macro jumps to it)
            succ[i] = nx + [lab[g] for g in k[1] if g != 'spu_ibf_top' or g in lab]
        else: succ[i] = nx
    pred = [[] for _ in range(n)]
    for i in range(n):
        for j in succ[i]: pred[j].append(i)

    # store-anticipated (backward, must)
    ant_in = [ALL] * n; ant_out = [ALL] * n
    ch = True
    while ch:
        ch = False
        for i in range(n - 1, -1, -1):
            k = kinds[i]; t = k[0]
            o = ALL
            for j in succ[i]: o &= ant_in[j]
            if not succ[i]: o = 0
            if t == K_DEF: v = o & ~(1 << k[1])
            elif t == K_LOAD: v = o & ~k[1]
            elif t == K_WB: v = o | k[1]
            elif t == K_CEXIT: v = o & k[1]
            elif t in (K_EXIT, K_X): v = 0
            else: v = o
            if o != ant_out[i] or v != ant_in[i]:
                ant_out[i] = o; ant_in[i] = v; ch = True
    cand = {i for i, k in enumerate(kinds) if k[0] == K_DEF and (ant_out[i] >> k[1]) & 1}

    while True:
        # available (forward, must): ctx->gpr[K] == rK
        av_in = [ALL] * n; av_out = [ALL] * n
        ch = True
        while ch:
            ch = False
            for i in range(n):
                k = kinds[i]; t = k[0]
                a = ALL
                for p in pred[i]: a &= av_out[p]
                if i == 0: a = 0
                if t == K_DEF: v = (a | (1 << k[1])) if i in cand else (a & ~(1 << k[1]))
                elif t == K_LOAD: v = a | k[1]
                elif t == K_WB: v = a | k[1]
                elif t in (K_EXIT, K_X): v = 0
                else: v = a
                if a != av_in[i] or v != av_out[i]:
                    av_in[i] = a; av_out[i] = v; ch = True
        # stores that must stay, propagated back to the defs that reach them
        bad_in = [0] * n; bad_out = [0] * n
        ch = True
        while ch:
            ch = False
            for i in range(n - 1, -1, -1):
                k = kinds[i]; t = k[0]
                o = 0
                for j in succ[i]: o |= bad_in[j]
                if t == K_WB: v = (k[1] & ~av_in[i]) | (o & ~k[1])
                elif t == K_CEXIT: v = (k[1] & ~av_in[i]) | o
                elif t == K_DEF: v = o & ~(1 << k[1])
                elif t == K_LOAD: v = o & ~k[1]
                elif t in (K_EXIT, K_X): v = 0
                else: v = o
                if o != bad_out[i] or v != bad_in[i]:
                    bad_out[i] = o; bad_in[i] = v; ch = True
        drop = {i for i in cand if (bad_out[i] >> kinds[i][1]) & 1}
        if not drop: break
        cand -= drop

    out = []; ins = rem = 0
    for i, s in enumerate(lines):
        k = kinds[i]; t = k[0]
        if t == K_DEF and i in cand:
            ind = s[:len(s) - len(s.lstrip())]
            out.append(s); out.append('%sctx->gpr[%d] = r%d;' % (ind, k[1], k[1])); ins += 1
            continue
        if t in (K_WB, K_CEXIT) and (k[1] & av_in[i]):
            gone = k[1] & av_in[i]
            def rep(m):
                kk = int(m.group(1))
                if m.group(1) == m.group(2) and (gone >> kk) & 1:
                    return '%s' % (VERIFY_FMT % (kk, kk) if _verify[0] else '')
                return m.group(0)
            ns = ST1.sub(rep, s)
            rem += bin(gone).count('1')
            ind = s[:len(s) - len(s.lstrip())]
            if t == K_WB:
                ns = ind + (re.sub(r'(?<=;) +', ' ', ns.strip()) or ';')
            else:
                st0 = ns.strip(); b = st0.index(' {')
                ns = ind + st0[:b] + re.sub(r'(?<=[;{]) +', ' ', st0[b:])
            out.append(ns); continue
        out.append(s)
    return out, ins, rem


VERIFY_FMT = 'spu_ewb_chk(ctx, %d, r%d);'
_verify = [False]

VERIFY_HELPER = r'''/* spu_merge.py --ewb-verify: a store the early write-back removed, checked instead. */
static unsigned long long s_ewb_n, s_ewb_d;
static __attribute__((noinline, cold)) void spu_ewb_rep(const spu_context* ctx, int k, int bad) {
    unsigned long long n = __atomic_load_n(&s_ewb_n, __ATOMIC_RELAXED), d = __atomic_load_n(&s_ewb_d, __ATOMIC_RELAXED);
    if (bad) fprintf(stderr, "[ewb] %s: DIFFER r%d pc=0x%05X\n", "%MOD%", k, (unsigned)ctx->pc);
    fprintf(stderr, "[ewb] %s: %llu checked, %llu differ\n", "%MOD%", n, d);
}
static inline void spu_ewb_chk(const spu_context* ctx, int k, u128 v) {
    unsigned long long n = __atomic_add_fetch(&s_ewb_n, 1, __ATOMIC_RELAXED);
    int bad = memcmp(&ctx->gpr[k], &v, 16) != 0;
    unsigned long long d = bad ? __atomic_add_fetch(&s_ewb_d, 1, __ATOMIC_RELAXED) : 0;
    if (__builtin_expect(bad ? d <= 8 : (n >= 1024 && !(n & (n - 1))), 0)) spu_ewb_rep(ctx, k, bad);
}
'''


def process(res, stats=None, verify=False):
    _verify[0] = verify
    L = res.split('\n')
    out = []; i = 0; tins = trem = nf = 0; mod = None; first_proto = None
    while i < len(L):
        s = L[i]
        if first_proto is None and FPROTO.match(s): first_proto = len(out)
        m = FDEF.match(s)
        if not m:
            out.append(s); i += 1; continue
        mod = m.group(1)
        j = i + 1
        while L[j] != '}': j += 1
        body, ins, rem = _func(L[i + 1:j], stats)
        out.append(s); out.extend(body); out.append('}')
        tins += ins; trem += rem; nf += 1
        i = j + 1
    if verify and mod:
        if first_proto is None: raise ValueError('ewb: no rm prototypes to anchor the verify helper')
        out[first_proto:first_proto] = VERIFY_HELPER.replace('%MOD%', mod).split('\n')
    if stats is not None:
        stats['ewb'] = (nf, tins, trem)
    return '\n'.join(out)


if __name__ == '__main__':
    import sys
    src = open(sys.argv[1]).read()
    st = {}
    r = process(src, st, verify='--verify' in sys.argv)
    if len(sys.argv) > 2 and not sys.argv[2].startswith('--'):
        open(sys.argv[2], 'w').write(r)
    print('ewb: %d functions, %d early stores, %d stores removed' % st['ewb'])
