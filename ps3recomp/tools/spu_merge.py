#!/usr/bin/env python3
"""spu_merge.py -- Apple (FPS, SPU job code): region-merged twin of a lifted WWS job module.

The lifter cuts SPU code into one C function per branch target ("piece") and links pieces with
    { ctx->pc = X; SPU_XFER(ctx, F); }          (musttail into F on the fast path)
spu_regcache.py keeps the SPU registers of ONE piece in host locals, so every hop between pieces
writes the dirty registers back to ctx->gpr and the next piece loads the ones it uses again. Mac profile
12-04: those exit stores + entry loads were ~13 % of the SPU lane threads' samples, most of it inside hot
loops that run through several pieces (e.g. 4FA8 -> 5240 -> 5408 -> 5994 -> ... -> 5598 -> 4FA8).

This pass builds, for each loop head H (a piece of a non-trivial strongly connected component of the
direct-transfer graph that is entered from outside it), ONE C function that holds H and the pieces of
its loop (breadth first along direct transfers, capped). A direct transfer to a piece of the region
becomes
    if (SPU_HOP_LOCAL(ctx, 0xXu)) goto loc_m<T>;     (spu_context.h: the SPU_XFER fast-path test and its
    { ctx->pc = X; SPU_XFER(ctx, F); }                per-hop work, then 1 = stay in this function)
so a loop runs with its registers in locals. Each hop first writes back the registers its piece made
dirty (SPU_RC_FLUSH: spu_regcache.py spills there but does NOT reload), as the rc twin does at its exit;
without that the may-dirty set of a loop is every register the loop writes, so every exit wrote back ~90
registers and all of them stayed live through the loop (12-04: 2x the code, 5x the stack spills, no gain).
A hop that fails the gate (bit 0 of g_spu_hop_gate, or an SPU interrupt pending) leaves through the
trampoline (g_spu_trampoline_fn = F; return), which is what SPU_XFER does in that case. A target outside
the region is the old transfer, unchanged. Every other piece is exactly its spu_recomp_rc.c form.
--no-flush / --no-cold (test): the first form (write-backs only at real exits; SPU_XFER fallback).
--hopk (Apple test, own output file via PORT_SPU_MERGE_ARGS): spu_hopk.py moves write-backs that are dead on the
local hop path (the target assigns the register first) behind the hop gate; run-time switch SPU_RM_HOPK
(spu_rm_hopk.h; =0 old stores, SPU_RM_HOPK_PHASE=0|1, SPU_RM_HOPK_VERIFY=1 poison).
Hot block local (default since 12-05): the SPU hot block pointer kept in a local per function for the lifted
call returns (spu_rm_hotl.h; run-time SPU_RM_HOTL=0 old lookup, SPU_RM_HOTL_PHASE=0..5; iPad in-run A/B with
SPU_HOP_STEPS +1.6 %). --no-hotl: the old per-call lookup in the generated code. --hotl is still accepted.
--hdl (Apple test): lifted call brackets store host_depth from the value read at function entry, not ++/--
(spu_rm_hdl.h; run-time SPU_RM_HDL=0 old, SPU_RM_HDL_PHASE=0..5, SPU_RM_HDL_VERIFY=1 checks every call).
--dwb (Apple test): write-backs of registers dead at the hop / exit / call target left out (spu_dwb.py: guest
register liveness over the plain lifted code + the module's switch tables); the old body stays beside the new one
(spu_rm_dwb.h; run-time SPU_RM_DWB=0 old, SPU_RM_DWB_PHASE=0..5, SPU_RM_DWB_VERIFY=1 poison + entry check).
Not with --hopk. Lean drops (default since 12-05, iPad build vs build +2.9 %, two ABBA runs): the same drops
with no old body beside it (no entry dispatch, no SPU_RM_DWB / _PHASE / _VERIFY: compile-time only; verify with a
--dwb build). --no-dwb: no drops (the old output). --dwb-lean is still accepted (no effect). The old test forms
--hopk, --no-flush and --no-cold leave the drops out unless --dwb is given, so their output stays as it was.
Early write-back (spu_ewb.py, last pass; default since 12-06 with the lean drops, iPad build vs build +5.6 %,
ABCCBA): a dirty register is stored right after its definition when every path from there reaches a kept write-back
of it first, and the write-backs it makes redundant go; the value no longer has to stay in a host register or a
stack slot until the hop / exit / call. Compile-time only. --no-ewb: the 12-05 output (lean drops, no early
write-back). --ewb still forces it (e.g. with --no-dwb or --dwb, which leave it out by themselves, as do --hopk,
--no-flush and --no-cold, so their output stays as it was).
--ewb-verify: same, each removed write-back becomes a check (logs "[ewb] <module>: N checked, M differ"). Not with --hopk.
--shuf1 (Apple test): shufb with both sources the same register is emitted as spu_shufb1(a, c) (spu_helpers_vec.h:
one TBL on a instead of TBL2 on the pair {a, a}; same result for every control byte, tests/test_spu_shufb1.c).
Same pipeline as the rc twin: spu_regcache.py (patched to accept the new labels / gotos and to treat
SPU_XFER as a function exit), spu_ibfast.py, spu_v200.py.

Output: spu_recomp_rm.c beside spu_recomp.c, symbols <P>_rm_spu_*, pairs handed to the runtime with
spu_rm_add_pairs (spu_channels.c; SPU_MERGE=0 serves the rc twin instead, SPU_MERGE_PHASE=0|1 for A/B).
Usage: spu_merge.py <module dir> [--cap LINES] [--max N] [--no-chains] [--no-flush] [--no-cold] [--hopk] [--no-hotl] [--hdl] [--dwb] [--no-dwb] [--ewb] [--no-ewb] [--ewb-verify] [--shuf1] [--stats] [--heads]
Chains (default since 12-05): single-entry regions, so straight-line chains of pieces merge too (more code;
iPad in-run A/B +1.1 % and +1.4 % over loop regions only). --no-chains: loop regions only (the first form).
--chains is still accepted (no effect).
"""
import os, re, sys, importlib.util, tempfile, shutil, subprocess

HERE = os.path.dirname(os.path.abspath(__file__))
def _load(name):
    spec = importlib.util.spec_from_file_location('_merge_' + name, os.path.join(HERE, name + '.py'))
    m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m); return m

FDEF = re.compile(r'^void (\w+)_spu_func_([0-9A-F]{8})\(spu_context\* ctx\) \{$')
XF = re.compile(r'^(\s*)(?:if \((.*)\) )?\{ ctx->pc = 0x([0-9A-Fa-f]+)u?; SPU_XFER\(ctx, (\w+)_spu_func_([0-9A-F]{8})\); \}\s*$')
LINKX = re.compile(r'^(\s*)(ctx->gpr\[\d+\] = spu_link\(0x[0-9A-Fa-f]+u?\);) (\{ ctx->pc = 0x[0-9A-Fa-f]+u?; SPU_XFER\(ctx, \w+\); \})\s*$')
CALL = re.compile(r'\b(\w+)_spu_func_([0-9A-F]{8})\(ctx\);')
LBL = re.compile(r'\bloc_([0-9A-Fa-f]{8})\b')

def parse(src):
    """-> (lines, {addr: (start, end)}) ; body = lines[start+1:end], lines[end] == '}'"""
    lines = src.split('\n'); funcs = {}; P = None; i = 0
    while i < len(lines):
        m = FDEF.match(lines[i])
        if m:
            if P is None: P = m.group(1)
            j = i + 1
            while lines[j] != '}': j += 1
            funcs[int(m.group(2), 16)] = (i, j); i = j
        i += 1
    return lines, funcs, P

def split_link(body):
    out = []
    for l in body:
        m = LINKX.match(l)
        if m: out += [m.group(1) + m.group(2), m.group(1) + m.group(3)]
        else: out.append(l)
    return out

def xfers(body, P):
    """direct transfers of a piece: [(line index, cond or None, pc, target)] (same module, pc == target)"""
    r = []
    for k, l in enumerate(body):
        m = XF.match(l)
        if not m or m.group(4) != P: continue
        pc = int(m.group(3), 16); t = int(m.group(5), 16)
        if pc != t: continue
        r.append((k, m.group(2), pc, t))
    return r

def sccs(nodes, succ):
    """Tarjan (iterative) -> {node: scc id}, [members]"""
    idx = {}; low = {}; on = set(); st = []; comp = {}; comps = []; n = [0]
    for v0 in nodes:
        if v0 in idx: continue
        work = [(v0, iter(succ[v0]))]; idx[v0] = low[v0] = n[0]; n[0] += 1; st.append(v0); on.add(v0)
        while work:
            v, it = work[-1]
            for w in it:
                if w not in idx:
                    idx[w] = low[w] = n[0]; n[0] += 1; st.append(w); on.add(w)
                    work.append((w, iter(succ[w]))); break
                elif w in on: low[v] = min(low[v], idx[w])
            else:
                work.pop()
                if work: low[work[-1][0]] = min(low[work[-1][0]], low[v])
                if low[v] == idx[v]:
                    c = []
                    while True:
                        w = st.pop(); on.discard(w); comp[w] = len(comps); c.append(w)
                        if w == v: break
                    comps.append(c)
    return comp, comps

def plan(lines, funcs, P, cap, maxn, is_pure, chains=False):
    bodies = {a: split_link(lines[s + 1:e]) for a, (s, e) in funcs.items()}
    xs = {a: [x for x in xfers(b, P) if x[3] in funcs and x[3] != 0 and (x[1] is None or is_pure('if (' + x[1] + ')'))]
          for a, b in bodies.items()}
    succ = {a: sorted(set(x[3] for x in xs[a])) for a in funcs}
    comp, comps = sccs(sorted(funcs), succ)
    callers = set()
    for b in bodies.values():
        for l in b:
            for m in CALL.finditer(l):
                if m.group(1) == P: callers.add(int(m.group(2), 16))
    preds = {a: set() for a in funcs}
    for a in funcs:
        for t in succ[a]: preds[t].add(a)
    loopc = set(ci for ci, c in enumerate(comps) if len(c) > 1 or c[0] in succ[c[0]])
    ext = {t: set(q for q in preds[t] if comp[q] != comp[t]) for t in funcs}
    if not chains:
        # stage 1 (default): one region per loop entry: the pieces of its loop only
        heads = {}
        for ci in sorted(loopc):
            c = comps[ci]
            hs = [t for t in c if t in callers or ext[t]] or [min(c)]
            for h in sorted(hs):
                members = [h]; seen = {h}; q = [h]; size = len(bodies[h])
                while q:
                    f = q.pop(0)
                    for t in succ[f]:
                        if t in seen or comp[t] != ci: continue
                        if size + len(bodies[t]) > cap or len(members) >= maxn: continue
                        seen.add(t); members.append(t); q.append(t); size += len(bodies[t])
                heads[h] = members
        heads = {h: m for h, m in heads.items() if len(m) > 1}
        return bodies, xs, heads, comps, succ
    # stage 2 (--chains): single-entry regions, straight-line chains included.
    # region starts: entered by a call, from several places, or from nowhere we can see (indirect only). A piece with
    # exactly one predecessor outside its loop is absorbed into the region of that predecessor; a loop piece entered
    # only from inside its loop is absorbed into the region of its loop's entry (lowest address if none is visible).
    start = set()
    for ci, c in enumerate(comps):
        for t in c:
            if t in callers or len(ext[t]) >= 2: start.add(t)
            elif len(ext[t]) == 0 and ci not in loopc: start.add(t)
        if ci in loopc and not any(t in callers or ext[t] for t in c): start.add(min(c))
    def region(h):
        members = [h]; seen = {h}; q = [h]; size = len(bodies[h])
        while q:
            f = q.pop(0)
            for t in succ[f]:
                if t in seen: continue
                if t in start and not (comp[t] == comp[h] and comp[h] in loopc): continue
                if size + len(bodies[t]) > cap or len(members) >= maxn: continue
                seen.add(t); members.append(t); q.append(t); size += len(bodies[t])
        return members
    heads = {}
    todo = sorted(start)
    while todo:
        for h in todo: heads[h] = region(h)
        covered = set(g for m in heads.values() for g in m)
        todo = sorted(t for t in funcs if t not in covered and t not in heads)   # cut off by a cap: a start of its own
        start.update(todo)
    heads = {h: m for h, m in heads.items() if len(m) > 1}
    return bodies, xs, heads, comps, succ

HOPK = False           # --hopk: spu_hopk.py post-pass
HOTL = True            # default; --no-hotl off: spu_hopk.process_hotl (hot block pointer local)
HDL = False            # --hdl: spu_hopk.process_hdl (host_depth from the function-entry value)
DWB = True             # default (lean); --no-dwb off: spu_dwb.process (dead write-backs at hop / exit / call left out)
DWB_LEAN = True        # default; --dwb: the switchable test form (old body beside the new one)
EWB = 0                # --ewb: spu_ewb.py early write-back (1); --ewb-verify: removed write-backs checked (2)
SHUF1 = False          # --shuf1: spu_shufb(rA, rA, rC) -> spu_shufb1(rA, rC)
FLUSH_HOPS = True      # --no-flush: no write-back at a hop
COLD_FB = True         # --no-cold: a failed hop runs SPU_XFER (its test again) instead of the trampoline

def merged_body(h, members, bodies, xs, P):
    mem = set(members); out = []; kn = [0]
    for g in members:
        b = bodies[g]; xi = {x[0]: x for x in xs[g]}
        out.append('loc_m%08X:' % g)
        for k, l in enumerate(b):
            if g != h: l = LBL.sub(lambda m: 'loc_%s_m%08X' % (m.group(1), g), l)
            x = xi.get(k)
            if x is None or x[3] not in mem: out.append(l); continue
            ind = l[:len(l) - len(l.lstrip())]
            xl = '%s{ ctx->pc = 0x%X; SPU_XFER(ctx, %s_spu_func_%08X); }' % (ind, x[2], P, x[3])
            if COLD_FB: xl = '%s{ ctx->pc = 0x%X; g_spu_trampoline_fn = %s_spu_func_%08X; return; }' % (ind, x[2], P, x[3])
            hop = '%sif (SPU_HOP_LOCAL(ctx, 0x%Xu)) goto loc_m%08X;' % (ind, x[2], x[3])
            fl = [ind + 'SPU_RC_FLUSH;'] if FLUSH_HOPS else []
            if x[1] is None: out += fl + [hop, xl]
            else:
                kn[0] += 1; kl = 'loc_k%d_m%08X' % (kn[0], h)
                out += ['%sif (!(%s)) goto %s;' % (ind, x[1], kl)] + fl + [hop, xl, kl + ':']
        out.append('\treturn;')
    return out

def build(path, cap, maxn, stats=False, chains=False, outname='spu_recomp_rm.c'):
    d = os.path.dirname(os.path.abspath(path))
    src = open(path, encoding='utf-8', errors='surrogateescape').read()
    # shared state owned by the plain lifted TU (e.g. lodx_v233.h LODX233_OWNER): the twin only declares it
    src = re.sub(r'^#define \w+_OWNER\b[^\n]*\n', '', src, flags=re.M)
    rc = _load('spu_regcache')
    HOP = re.compile(r'SPU_HOP_LOCAL\(ctx, 0x[0-9A-Fa-f]+u\)')
    _pure = rc.is_pure
    rc.is_pure = lambda s: _pure(HOP.sub('', s))
    rc.LABEL = re.compile(r'^\s*(loc_\w+):\s*$')
    rc.GOTO = re.compile(r'^\s*(?:if \((.*)\) )?goto (loc_\w+);\s*$')
    rc.NORET = re.compile(r'\breturn\b|\bSPU_RET\b|\bSPU_RET_REG\b|\bSPU_FAST_XFER\b|\bSPU_TAILCALL\b|\bSPU_XFER\b')
    lines, funcs, P = parse(src)
    if not funcs: return None
    bodies, xs, heads, comps, succ = plan(lines, funcs, P, cap, maxn, rc.is_pure, chains)
    tot = sum(len(b) for b in bodies.values())
    add = sum(sum(len(bodies[g]) for g in m[1:]) for m in heads.values())
    loops = [c for c in comps if len(c) > 1 or c[0] in succ[c[0]]]
    info = dict(funcs=len(funcs), lines=tot, loops=len(loops), regions=len(heads), added=add,
                biggest=max([sum(len(bodies[g]) for g in m) for m in heads.values()] or [0]),
                pieces=max([len(m) for m in heads.values()] or [0]))
    if stats: return info, heads
    # merged source: heads get their region, every other piece stays as lifted (link-split lines are equivalent)
    out = []; i = 0
    starts = {s: a for a, (s, e) in funcs.items()}
    while i < len(lines):
        a = starts.get(i)
        if a is None: out.append(lines[i]); i += 1; continue
        s, e = funcs[a]
        out.append(lines[s])
        out += merged_body(a, heads[a], bodies, xs, P) if a in heads else lines[s + 1:e]
        out.append('}'); i = e + 1
    msrc = '\n'.join(out)
    dst, nf = rc.xform_file(msrc)
    dst, _ = rc.twin(dst, msrc)
    dst = re.sub(r'^(#include "[./]*(?:runtime/spu/)?spu_helpers\.h"[^\n]*)$', r'\1\n#include "spu_helpers_vec.h"', dst, count=1, flags=re.M)
    if 'spu_helpers_vec.h' not in dst: raise ValueError('no spu_helpers.h include in ' + path)
    tmp = tempfile.mkdtemp(prefix='spu_merge_')
    try:
        t = os.path.join(tmp, 'spu_recomp_rc.c')
        open(t, 'w', encoding='utf-8', errors='surrogateescape', newline='\n').write(dst)
        ibf = _load('spu_ibfast')
        ibf.process(t)
        r = subprocess.run([sys.executable, os.path.join(HERE, 'spu_v200.py'), t], capture_output=True, text=True)
        if r.returncode: raise RuntimeError('spu_v200.py failed: ' + r.stderr)
        res = open(t, encoding='utf-8', errors='surrogateescape').read()
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    # a merged function spu_regcache.py left alone (no registers in locals, e.g. data lifted as code) keeps the
    # bare SPU_RC_FLUSH marker: nothing to write back there
    res = res.replace('SPU_RC_FLUSH;', ';')
    res = re.sub(r'\b' + re.escape(P) + r'_rc_spu_', P + '_rm_spu_', res)
    res = res.replace('spu_rc_add_pairs', 'spu_rm_add_pairs').replace('s_spu_rc_pairs', 's_spu_rm_pairs')
    res = res.replace(P + '_rc_pairs_ctor', P + '_rm_pairs_ctor')
    if HOTL:
        import spu_hopk
        res, hst = spu_hopk.process_hotl(res)
        if stats: info.update(hst)
    if HDL:
        import spu_hopk
        res, hst = spu_hopk.process_hdl(res)
        if stats: info.update(hst)
    if DWB:
        if HOPK: raise ValueError('--dwb and --hopk do not mix')
        import spu_dwb
        res, hst = spu_dwb.process(res, d, lean=DWB_LEAN)
        if stats: info.update(('dwb_' + k, v) for k, v in hst.items())
    if HOPK:
        import spu_hopk
        res, hst = spu_hopk.process(res)
        if stats: info.update(('hopk_' + k, v) for k, v in hst.items())
    if EWB:
        if HOPK: raise ValueError('--ewb and --hopk do not mix')
        import spu_ewb
        est = {}
        res = spu_ewb.process(res, est, verify=EWB == 2)
        if stats: info['ewb_fn_early_removed'] = '%d/%d/%d' % est['ewb']
    if SHUF1:
        res, n1 = re.subn(r'\bspu_shufb\((r\d+), \1, ', r'spu_shufb1(\1, ', res)
        if stats: info['shuf1'] = n1
    hdr = ('/* GENERATED by ps3recomp/tools/spu_merge.py from spu_recomp.c -- region-merged twin (%d regions, '
           '+%d lines; cap %d lines / %d pieces%s) */\n' % (len(heads), add, cap, maxn, ('; chains' if chains else '') + ('; hopk' if HOPK else '') + ('; hotl' if HOTL else '') + ('; hdl' if HDL else '') + (('; dwb-lean' if DWB_LEAN else '; dwb') if DWB else '') + ('; ewb-verify' if EWB == 2 else '; ewb' if EWB else '') + ('; shuf1' if SHUF1 else '')))
    out = os.path.join(d, outname)
    try: same = open(out, encoding='utf-8', errors='surrogateescape', newline='').read() == hdr + res
    except OSError: same = False
    if not same:   # unchanged output keeps its time stamp: no rebuild of the twin after a tool-only change
        tmpo = out + '.tmp'
        open(tmpo, 'w', encoding='utf-8', errors='surrogateescape', newline='\n').write(hdr + res)
        os.replace(tmpo, out)
    return info, heads

def main():
    a = sys.argv[1:]
    cap = int(a[a.index('--cap') + 1]) if '--cap' in a else 1500
    chains = '--no-chains' not in a     # default on since 12-05; --chains accepted, no effect
    maxn = int(a[a.index('--max') + 1]) if '--max' in a else (64 if chains else 32)
    stats = '--stats' in a
    # --out <name>: file name beside spu_recomp.c (default spu_recomp_rm.c). A build with test arguments
    # writes its own file, so it does not overwrite the default form that other build folders compile.
    outname = a[a.index('--out') + 1] if '--out' in a else 'spu_recomp_rm.c'
    global FLUSH_HOPS, COLD_FB, HOPK, HOTL, HDL, DWB, DWB_LEAN, EWB, SHUF1
    HOPK = '--hopk' in a
    HOTL = '--no-hotl' not in a        # default on since 12-05; --hotl accepted, no effect
    HDL = '--hdl' in a
    # lean drops are the default since 12-05; --dwb = the switchable test form; --dwb-lean accepted, no effect.
    # The old test forms (--hopk, --no-flush, --no-cold) keep their old output unless --dwb is given.
    DWB_LEAN = '--dwb' not in a
    DWB = '--dwb' in a or not ('--no-dwb' in a or '--hopk' in a or '--no-flush' in a or '--no-cold' in a)
    # early write-back: default since 12-06 on the lean-drop output; --no-ewb = the 12-05 output. The other forms
    # (--no-dwb, --dwb, --hopk, --no-flush, --no-cold) leave it out unless --ewb is given.
    EWB = 2 if '--ewb-verify' in a else 1 if ('--ewb' in a or (DWB and DWB_LEAN and '--no-ewb' not in a)) else 0
    SHUF1 = '--shuf1' in a
    FLUSH_HOPS = '--no-flush' not in a
    COLD_FB = '--no-cold' not in a
    skip = {a.index('--out') + 1} if '--out' in a else set()
    paths = [x for i, x in enumerate(a) if not x.startswith('--') and not x.isdigit() and i not in skip]
    for p in paths:
        f = os.path.join(p, 'spu_recomp.c') if os.path.isdir(p) else p
        r = build(f, cap, maxn, stats, chains, outname)
        if r is None: print('%-40s no functions' % p); continue
        info, heads = r
        print('%-34s %s' % (os.path.basename(os.path.dirname(os.path.abspath(f))), ' '.join('%s=%s' % kv for kv in info.items())))
        if '--heads' in a:
            for h, m in sorted(heads.items()):
                print('   %X: %s' % (h, ' '.join('%X' % g for g in m)))

if __name__ == '__main__': main()
