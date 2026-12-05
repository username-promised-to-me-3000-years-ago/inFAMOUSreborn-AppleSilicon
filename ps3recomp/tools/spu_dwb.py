#!/usr/bin/env python3
"""spu_dwb.py -- Apple (FPS, SPU job code): drop write-backs of dead SPU registers in the region-merged twin.

spu_merge.py writes the dirty registers of a piece back to ctx->gpr (SPU_RC_FLUSH) before each
    hop       ctx->gpr[a] = ra; ...;  if (SPU_HOP_LOCAL(ctx, 0xXu)) goto loc_m<T>;  { ... trampoline T; return; }
    exit      ctx->gpr[a] = ra; ...;  { ctx->pc = 0xX; SPU_XFER(ctx, F_X); }
    call      ctx->gpr[a] = ra; ...;  ctx->gpr[0] = spu_link(0xK); { ... F_Q(ctx); ...drain_call(ctx, 0xK); ... }
Mac lean profile 12-05: ~17 % of the merged functions' samples are these stores, plus the spill reloads that feed
them. Many of the registers are dead there: every path from the target assigns them before anything reads them.

This pass computes guest register liveness over the module's plain lifted code (spu_recomp.c) and drops the
write-backs of registers that are dead at the target (hop / exit: live-in of X; call: registers Q may read before
it writes them, plus the live-in of the return point K). r0, r1 and r2 are always stored (link, stack pointer,
the runtime's job snapshots).

Why the registers that stay in ctx->gpr are still right: a register dead at a point is assigned on every path from
there before any read, so any later reader of ctx->gpr (a later piece, the trampoline, a call's callee) sees the
newer value, which the regcache made dirty and stores at its own exit like any other.

Liveness (interprocedural, guest level):
  * statements: register ops (defs/uses), branches on registers, direct transfers (SPU_XFER), direct calls
    (brsl: the callee returns to the next instruction), returns (bi $r0), indirect branches.
  * summary pass: a return uses r0 only -> UE(Q) = registers Q may read before writing them.
  * site pass: a return uses the union of the live sets after every call site of the procedures whose code reaches
    it (reached without entering callees). A call: live = (UE(Q) | live after the call) - r0.
  * a return reached from the job entry, or from a function no transfer/call/table names (entered from outside),
    is live ALL; so is any statement this pass does not understand, an indirect call (its callee's returns also
    see the live set after every indirect call), stop, halt.
  * indirect branches: brsl-to-next + ai/bi (interrupt enable/disable) is resolved by constant propagation;
    switch tables are read from the module image (`bi` followed by a table some `ila` names: entries relative to
    the table, the lift_jobmods.py rule, or absolute LS addresses when the `ila` names BASE + table, the inFAMOUS
    form; every in-range entry must be a lifted function, else the site stays open); any other indirect branch is
    live ALL and may reach every function.
Assumptions: a direct call returns to its link address (the drain-resume path is for job returns through a hand
made r0, which are external entries here); SPU interrupt handlers save and restore the registers they use and
do not read the interrupted code's dead registers.

Output: a merged function with at least one dropped store gets two copies of its body:
    static void F_dwb(ctx)   dropped stores gone
    static void F_dwbv(ctx)  dropped stores write a poison value (tagged with the function, the kind and the target);
                             at entry, checks that no register live there (summary pass) holds the poison
                             (spu_dwb_check: "N checked, M differ"; registers only the site pass calls live: "ctx")
and F itself (the original body, unchanged) starts with SPU_DWB_ENTRY (spu_rm_dwb.h), which picks the body by
g_spu_dwb (spu_channels.c): 1 = F_dwb (SPU_RM_DWB, default on in --dwb builds), 0 = old (SPU_RM_DWB=0, or
SPU_RM_DWB_PHASE=0..5), 2 = F_dwbv (SPU_RM_DWB_VERIFY=1). The bodies may mix freely between invocations (a hop
or exit leaves ctx->gpr right for both), so a phase change is safe at any time.

Used by spu_merge.py --dwb (test argument: its own output file). Standalone: spu_dwb.py --stats <module dir>...
"""
import os, re, sys, json, struct, collections

ALL = (1 << 128) - 1
BASE = 0x4000
KEEP = 0x7                  # r0, r1, r2: always written back

# ---------------------------------------------------------------- plain lifted code (spu_recomp.c)
FN = re.compile(r'^void (\w+)_spu_func_([0-9A-F]{8})\(spu_context\* ctx\) \{$')
LABEL = re.compile(r'^\s*loc_([0-9A-F]{8}):\s*;?\s*$')
G = re.compile(r'ctx->gpr\[(\d+)\]')
DEF = re.compile(r'^ctx->gpr\[(\d+)\] = (.*);$')
LSWR = re.compile(r'^spu_ls_write128\(ctx, (.*)\);$')
GOTO = re.compile(r'^if \((.*)\) goto loc_([0-9A-F]{8});$')
UGOTO = re.compile(r'^goto loc_([0-9A-F]{8});$')
XFER = re.compile(r'^(?:if \((.*)\) )?\{ ctx->pc = 0x([0-9A-Fa-f]+); SPU_XFER\(ctx, (\w+)_spu_func_([0-9A-F]{8})\); \}$')
CALL = re.compile(r'^ctx->gpr\[0\] = spu_link\(0x([0-9A-Fa-f]+)\); \{ int32_t _si = \(int32_t\)ctx->image_id; ctx->host_depth\+\+; '
                  r'(\w+)_spu_func_([0-9A-F]{8})\(ctx\); spu_drain_call\(ctx, 0x([0-9A-Fa-f]+)\); ctx->host_depth--; '
                  r'spu_img_restore\(ctx, _si\); \}$')
ICALL = re.compile(r'^\{ uint32_t _bt = ctx->gpr\[\d+\]\._u32\[0\]; ctx->gpr\[0\] = spu_link\(0x([0-9A-Fa-f]+)\); \{ '
                   r'int32_t _si = \(int32_t\)ctx->image_id; ctx->pc = _bt; ctx->host_depth\+\+; spu_indirect_branch\(ctx\); '
                   r'spu_drain_call\(ctx, 0x([0-9A-Fa-f]+)\); ctx->host_depth--; spu_img_restore\(ctx, _si\); \} \}$')
RET = re.compile(r'^(?:if \((.*)\) \{ )?(?:ctx->int_enable = [01]; )?SPU_RET\(ctx\);(?: \})?$')
CRET = re.compile(r'^if \((.*)\) \{ (?:ctx->int_enable = [01]; )?ctx->pc = ctx->gpr\[0\]\._u32\[0\]; g_spu_trampoline_fn = spu_indirect_branch; return; \}$')
IBR = re.compile(r'^(?:ctx->int_enable = [01]; )?ctx->pc = ctx->gpr\[(\d+)\]\._u32\[0\]; g_spu_trampoline_fn = spu_indirect_branch; return;$')
LINKX = re.compile(r'^ctx->gpr\[(\d+)\] = spu_link\(0x([0-9A-Fa-f]+)\); \{ ctx->pc = 0x([0-9A-Fa-f]+); SPU_XFER\(ctx, (\w+)_spu_func_([0-9A-F]{8})\); \}$')
STOP = re.compile(r'^ctx->stop_code = (?:0x[0-9A-Fa-f]+|\d+)u; ctx->status = SPU_STATUS_STOPPED_BY_STOP; spu_stop\(ctx\); return;$')
SKIP = re.compile(r'^(/\*[^*]*\*/\s*)?;$')
CONSTI = re.compile(r'^ctx->gpr\[(\d+)\] = spu_ila?\((0x[0-9A-Fa-f]+|-?\d+)\);$')
AI = re.compile(r'^ctx->gpr\[(\d+)\] = spu_ai\(ctx->gpr\[(\d+)\], (-?\d+)\);$')
# helpers that take ctx but never read or write ctx->gpr (channel and LS helpers): plain register ops
CTX_OK = re.compile(r'\b(spu_\w+)\(ctx, ')
CTX_FN_OK = {'spu_rdch', 'spu_wrch', 'spu_ls_read128', 'spu_rchcnt'}


def _mask(s):
    m = 0
    for x in G.findall(s): m |= 1 << int(x)
    return m


def _pure_rhs(e):
    """an expression of guest registers and helpers that cannot read ctx->gpr behind our back"""
    for m in CTX_OK.finditer(e):
        if m.group(1) not in CTX_FN_OK: return False
    e2 = CTX_OK.sub('', e).replace('ctx->gpr[', '')
    return 'ctx' not in e2 and '{' not in e2 and ';' not in e2


def parse(path):
    """-> funcs {addr: {'st': [stmt], 'lab': {addr: index}, 'raw': [text]}}, prefix, Counter of unknown lines.
    stmt: ('op', def, use) ('goto', use, label, cond) ('xfer', use, target, cond) ('call', Q, K) ('icall', K)
          ('ret', use, cond) ('ibr', use, reg, targets|None) ('stop',) ('all', indirect)"""
    funcs = collections.OrderedDict(); cur = None; prefix = None; unk = collections.Counter()
    for line in open(path, encoding='utf-8', errors='surrogateescape'):
        line = line.rstrip('\n')
        m = FN.match(line)
        if m:
            prefix = m.group(1); cur = int(m.group(2), 16); funcs[cur] = {'st': [], 'lab': {}, 'raw': []}; continue
        if cur is None: continue
        if line == '}': cur = None; continue
        f = funcs[cur]; s = line.strip()
        m = LABEL.match(line)
        if m: f['lab'][int(m.group(1), 16)] = len(f['st']); continue
        if not s or SKIP.match(s): continue
        st = None
        m = CALL.match(s)
        if m and int(m.group(1), 16) == int(m.group(4), 16):
            st = ('call', int(m.group(3), 16), int(m.group(1), 16))
        if st is None:
            m = ICALL.match(s)
            if m and int(m.group(1), 16) == int(m.group(2), 16): st = ('icall', int(m.group(1), 16))
        if st is None:
            m = LINKX.match(s)
            if m and int(m.group(2), 16) == int(m.group(3), 16) == int(m.group(5), 16):
                f['st'] += [('op', 1 << int(m.group(1)), 0), ('xfer', 0, int(m.group(5), 16), False)]
                f['raw'] += [s, s]; continue
        if st is None:
            m = XFER.match(s)
            if m and int(m.group(2), 16) == int(m.group(4), 16):
                st = ('xfer', _mask(m.group(1) or ''), int(m.group(4), 16), m.group(1) is not None)
        if st is None:
            m = RET.match(s)
            if m: st = ('ret', _mask(m.group(1) or ''), m.group(1) is not None)
        if st is None:
            m = CRET.match(s)       # biz/binz/bihz/bihnz $r0: a conditional return
            if m and m.group(1).count('(') == m.group(1).count(')'): st = ('ret', _mask(m.group(1)) | 1, True)
        if st is None:
            m = IBR.match(s)
            if m: st = ('ibr', 1 << int(m.group(1)), int(m.group(1)), None)
        if st is None:
            m = GOTO.match(s)
            if m and m.group(1).count('(') == m.group(1).count(')') and 'ctx' not in m.group(1).replace('ctx->gpr[', ''):
                st = ('goto', _mask(m.group(1)), int(m.group(2), 16), True)
        if st is None:
            m = UGOTO.match(s)
            if m: st = ('goto', 0, int(m.group(1), 16), False)
        if st is None:
            m = DEF.match(s)
            if m and _pure_rhs(m.group(2)): st = ('op', 1 << int(m.group(1)), _mask(m.group(2)))
        if st is None:
            m = LSWR.match(s)
            if m and _pure_rhs(m.group(1)): st = ('op', 0, _mask(m.group(1)))
        if st is None:
            if s.startswith('spu_wrch(ctx, ') and s.endswith(');') and s.count(';') == 1 and _pure_rhs(s[14:-2]):
                st = ('op', 0, _mask(s))
        if st is None and STOP.match(s): st = ('stop',)
        if st is None:
            st = ('all', 'spu_indirect_branch' in s or 'trampoline' in s or 'goto' in s or 'SPU_XFER' in s)
            unk[re.sub(r'\d+', 'N', s)[:120]] += 1
        f['st'].append(st); f['raw'].append(s)
    for f in funcs.values():
        for k, v in f['lab'].items():
            if v > len(f['st']): raise ValueError('label past the end')
    return funcs, prefix, unk


def constprop(funcs):
    """indirect branches whose target is a constant (brsl to the next instruction, then `ai r2,r2,8; bi r2` for an
    interrupt enable/disable jump) become direct transfers"""
    predset = collections.defaultdict(set); linkin = {}
    for a, f in funcs.items():
        for i, st in enumerate(f['st']):
            if st[0] == 'xfer': predset[st[2]].add(a)
            if st[0] == 'call': predset[st[1]].add(a); predset[st[2]].add(('cont', a))
            if st[0] == 'icall': predset[st[1]].add(('cont', a))
    for a, f in funcs.items():
        for s in f['raw']:
            m = LINKX.match(s)
            if m: linkin[int(m.group(5), 16)] = (int(m.group(1)), int(m.group(2), 16))
    n = 0
    for a, f in funcs.items():
        c = {}
        if a in linkin and len(predset.get(a, ())) == 1 and not f['lab']: c[linkin[a][0]] = linkin[a][1]
        labs = set(f['lab'].values())
        for i, st in enumerate(f['st']):
            if i in labs: c = {}
            s = f['raw'][i]
            if st[0] == 'ibr' and st[2] in c and (c[st[2]] & 0x3FFFF) in funcs:
                f['st'][i] = ('xfer', st[1], c[st[2]] & 0x3FFFF, False); n += 1; c = {}; continue
            if st[0] == 'op':
                m = CONSTI.match(s); m2 = AI.match(s)
                if m: c[int(m.group(1))] = int(m.group(2), 0) & 0xFFFFFFFF
                elif m2 and int(m2.group(2)) in c: c[int(m2.group(1))] = (c[int(m2.group(2))] + int(m2.group(3))) & 0xFFFFFFFF
                else:
                    for r in range(128):
                        if st[1] >> r & 1: c.pop(r, None)
            elif st[0] == 'xfer' and not st[3] and LINKX.match(s): pass      # the LINKX pair: same text twice
            else: c = {}
    return n


def switch_tables(binpath, funcs):
    """switch tables per site: {(function, statement index): [targets]}. A `bi $rA` followed by a table that some
    `ila` names; two forms:
      relative (lift_jobmods.py switch_table_targets): ila names the image offset, entries = target - table
      absolute: ila names the LS address (load base + offset), entries = LS addresses of the cases
    The bi must be the only indirect branch on $rA in its function. Every entry must be a lifted function (else
    the site stays unresolved); trailing words that happen to name functions only add targets (safe)."""
    raw = open(binpath, 'rb').read()
    ilas = set()
    for off in range(0x30, len(raw) - 4, 4):
        w = struct.unpack_from('>I', raw, off)[0]
        if (w >> 25) & 0x7F == 0x21: ilas.add((w >> 7) & 0x3FFFF)
    starts = sorted(funcs)
    out = {}; nsw = 0
    lo, hi = BASE + 0x30, BASE + len(raw)
    for off in range(0x30, len(raw) - 16, 4):
        w = struct.unpack_from('>I', raw, off)[0]
        if (w >> 21) & 0x7FF != 0x1A8 or (w & 0x7F) != 0: continue      # bi $rA
        tbl = off + 4
        rel = tbl in ilas; ab = (BASE + tbl) in ilas
        if not rel and not ab: continue
        targets = []; bad = False
        for k in range((len(raw) - tbl) // 4):
            e = struct.unpack_from('>I', raw, tbl + 4 * k)[0]
            t = (BASE + ((tbl + e) & 0xFFFFFFFF)) if rel else e
            if t % 4 or not (lo <= t < hi): break
            if t not in funcs: bad = True; break
            targets.append(t)
        if bad or len(targets) < 2: continue
        nsw += 1
        ra = (w >> 7) & 0x7F; pc = BASE + off
        fa = max([s for s in starts if s <= pc], default=None)
        if fa is None: continue
        sites = [i for i, st in enumerate(funcs[fa]['st']) if st[0] == 'ibr' and st[2] == ra]
        if len(sites) != 1: continue
        out[(fa, sites[0])] = sorted(set(targets))
    return out, nsw


def solve(funcs, externals):
    """-> live-in per function (site pass), live before each call (Q, K), live-in per function (summary pass)"""
    addrs = list(funcs)
    callees = sorted(set(st[1] for f in funcs.values() for st in f['st'] if st[0] == 'call' and st[1] in funcs))

    def reach(a0):
        """returns reached from a0 without entering callees (over-approximate: unknown flow goes on)"""
        seen = set(); out = set(); stack = [(a0, 0)]; anyw = False
        while stack:
            a, i = stack.pop()
            if (a, i) in seen: continue
            seen.add((a, i))
            f = funcs.get(a)
            if f is None or i >= len(f['st']): continue
            st = f['st'][i]; k = st[0]
            if k in ('op', 'stop'): stack.append((a, i + 1)); continue
            if k in ('call', 'icall'):
                stack.append((a, i + 1))
                K = st[2] if k == 'call' else st[1]
                if K in funcs: stack.append((K, 0))     # the return point as a function of its own (resume)
                continue
            if k == 'goto':
                stack.append((a, f['lab'][st[2]]))
                if st[3]: stack.append((a, i + 1))
                continue
            if k == 'xfer':
                stack.append((st[2], 0))
                if st[3]: stack.append((a, i + 1))
                continue
            if k == 'ibr':
                if st[3] is not None:
                    for u in st[3]: stack.append((u, 0))
                elif not anyw:
                    anyw = True
                    for u in addrs: stack.append((u, 0))
                continue
            if k == 'ret':
                out.add((a, i))
                if st[2]: stack.append((a, i + 1))
                continue
            # 'all': unknown statement; goes on, and anywhere if it may branch
            stack.append((a, i + 1))
            if st[1] and not anyw:
                anyw = True
                for u in addrs: stack.append((u, 0))
        return out
    ret_all = set()
    for u in externals: ret_all |= reach(u)
    owners = collections.defaultdict(set)
    for q in callees:
        for r in reach(q): owners[r].add(q)
    sites = collections.defaultdict(list); isites = []
    for a, f in funcs.items():
        for i, st in enumerate(f['st']):
            if st[0] == 'call': sites[st[1]].append((a, i))
            if st[0] == 'icall': isites.append((a, i))

    def run(mode, UE=None):
        live = {a: [0] * (len(f['st']) + 1) for a, f in funcs.items()}
        for a in live: live[a][-1] = ALL                   # falling off the end of a lifted function: unknown
        entry = lambda t: live[t][0] if t in live else ALL
        changed = True
        while changed:
            changed = False
            if mode == 'L':
                cont = {}
                for q in callees:
                    m = 0
                    for (a, i) in sites[q]: m |= live[a][i + 1]
                    cont[q] = m
                icont = 0
                for (a, i) in isites: icont |= live[a][i + 1]
            for a, f in funcs.items():
                st = f['st']; L = live[a]; lab = f['lab']
                inner = True
                while inner:
                    inner = False
                    for i in range(len(st) - 1, -1, -1):
                        s = st[i]; k = s[0]; nxt = L[i + 1]
                        if k == 'op': v = (nxt & ~s[1]) | s[2]
                        elif k == 'goto': v = s[1] | L[lab[s[2]]] | (nxt if s[3] else 0)
                        elif k == 'xfer': v = s[1] | entry(s[2]) | (nxt if s[3] else 0)
                        elif k == 'call':
                            q = s[1]
                            ue = (UE[q] if q in funcs else ALL) if mode == 'L' else entry(q)
                            v = (ue | nxt) & ~1
                        elif k == 'ret':
                            if mode == 'S': ro = 1
                            elif (a, i) in ret_all or (a, i) not in owners: ro = ALL
                            else:
                                ro = 1 | icont
                                for q in owners[(a, i)]: ro |= cont[q]
                            v = s[1] | ro | (nxt if s[2] else 0)
                        elif k == 'ibr' and s[3] is not None:
                            v = s[1]
                            for u in s[3]: v |= entry(u)
                        else: v = ALL                         # icall, stop, unknown, unresolved indirect branch
                        if v != L[i]:
                            L[i] = v; inner = True; changed = True
        return live
    S = run('S')
    UE = {a: S[a][0] for a in funcs}
    L = run('L', UE)
    callive = {}
    for a, f in funcs.items():
        for i, st in enumerate(f['st']):
            if st[0] == 'call': callive[(st[1], st[2])] = L[a][i]
    return {a: L[a][0] for a in funcs}, callive, UE, dict(ret_all=len(ret_all), owned=len(owners))


def module_entry(moddir):
    name = os.path.basename(os.path.normpath(moddir))
    man = os.path.join(os.path.dirname(os.path.normpath(moddir)), 'jobmods_manifest.json')
    if os.path.exists(man):
        for m in json.load(open(man)):
            if m.get('name') == name: return m['base'] + m['entry_off'], name
    m = re.search(r'_e([0-9A-Fa-f]+)$', name)
    if not m: raise ValueError('no job entry for ' + moddir)
    return BASE + int(m.group(1), 16), name


def analyze(moddir):
    """-> (live-in per function, live before each call (Q, K), info, verify set per function). The verify set is
    the summary-pass live-in (registers read before written on a path that does not leave through a return): every
    way into the function stores at least that in any context. The site-pass live-in is a union over all callers'
    contexts (a return serves every call site), so a caller that left a register out because it is dead after
    its own call would show up there although nothing reads it: the verify body logs those apart ("ctx")."""
    plain = os.path.join(moddir, 'spu_recomp.c')
    funcs, prefix, unk = parse(plain)
    entry, name = module_entry(moddir)
    info = dict(funcs=len(funcs), unknown=sum(unk.values()))
    info['const_ibr'] = constprop(funcs)
    binp = os.path.join(os.path.dirname(os.path.normpath(moddir)), 'jobmods', name + '.bin')
    tabs = {}
    if os.path.exists(binp):
        tabs, info['switch'] = switch_tables(binp, funcs)
        for (a, i), t in tabs.items():
            st = funcs[a]['st'][i]
            funcs[a]['st'][i] = ('ibr', st[1], st[2], t)
    info['switch_sites'] = len(tabs)
    info['ibr_open'] = sum(1 for f in funcs.values() for st in f['st'] if st[0] == 'ibr' and st[3] is None)
    # entered from outside: the job entry, and every function no transfer, call, return point or table names
    named = set()
    for f in funcs.values():
        for st in f['st']:
            if st[0] == 'xfer': named.add(st[2])
            elif st[0] == 'call': named.add(st[1]); named.add(st[2])
            elif st[0] == 'icall': named.add(st[1])
            elif st[0] == 'ibr' and st[3] is not None: named.update(st[3])
    ext = sorted(set([entry]) | set(a for a in funcs if a not in named))
    info['external'] = len(ext)
    if entry not in funcs: raise ValueError('job entry %X not lifted in %s' % (entry, moddir))
    Lin, callive, UE, si = solve(funcs, ext)
    info.update(si)
    chk = {a: UE[a] for a in funcs}
    return Lin, callive, info, chk


# ---------------------------------------------------------------- merged twin (spu_recomp_rm*.c)
RMFN = re.compile(r'^void (\w+)_rm_spu_func_([0-9A-F]{8})\(spu_context\* ctx\) \{$')
WBL = re.compile(r'^(\s*)((?:ctx->gpr\[(\d+)\] = r\3;\s*)+)$')
WB1 = re.compile(r'ctx->gpr\[(\d+)\] = r(\d+);')
HOP = re.compile(r'^\s*if \(SPU_HOP_LOCAL\(ctx, 0x([0-9A-Fa-f]+)u\)\) goto loc_m([0-9A-F]{8});\s*$')
TRAMP = re.compile(r'^\s*\{ ctx->pc = 0x([0-9A-Fa-f]+); g_spu_trampoline_fn = \w+_spu_func_([0-9A-F]{8}); return; \}\s*$')
XF = re.compile(r'^\s*\{ ctx->pc = 0x([0-9A-Fa-f]+); SPU_XFER\(ctx, \w+_spu_func_([0-9A-F]{8})\); \}\s*$')
CL = re.compile(r'^\s*ctx->gpr\[0\] = spu_link\(0x([0-9A-Fa-f]+)\); \{ int32_t _si = \(int32_t\)ctx->image_id; [^{}]*?'
                r'\b\w+_spu_func_([0-9A-F]{8})\(ctx\); (?:spu_drain_call|SPU_DRAIN_CALL_HL)\(ctx, 0x([0-9A-Fa-f]+)\);[^{}]*\}\s*$')


def _target_live(body, k, Lin, callive):
    """(live set the write-back line body[k] must serve, poison tag), or None (not one of the three forms: keep it).
    Tag (verify): kind (1 hop, 2 exit, 3 call) << 20 | target (hop / exit address, call: the callee)."""
    if k + 1 >= len(body): return None
    n = body[k + 1]
    m = HOP.match(n)
    if m:
        x = int(m.group(1), 16); t = int(m.group(2), 16)
        tr = TRAMP.match(body[k + 2]) if k + 2 < len(body) else None
        if x != t or not tr or int(tr.group(1), 16) != x or int(tr.group(2), 16) != x: return None
        return (Lin[x], 1 << 20 | x) if x in Lin else None
    m = XF.match(n) or TRAMP.match(n)
    if m:
        x = int(m.group(1), 16)
        return (Lin[x], 2 << 20 | x) if int(m.group(2), 16) == x and x in Lin else None
    m = CL.match(n)
    if m and int(m.group(1), 16) == int(m.group(3), 16):
        q = int(m.group(2), 16); lv = callive.get((q, int(m.group(1), 16)))
        return (lv, 3 << 20 | q) if lv is not None else None
    return None


def process(res, moddir, stats=None, lean=False):
    """rm source text -> (new text, stats). Needs spu_recomp.c (and jobmods/<name>.bin) of the module.
    lean (--dwb-lean): F is the dropped-store body itself; no old body, no verify body, no entry dispatch."""
    Lin, callive, info, chk = analyze(moddir)
    st = dict(info, wb_lines=0, wb=0, dropped=0, fn_changed=0)
    lines = res.split('\n'); out = []; i = 0
    while i < len(lines):
        m = RMFN.match(lines[i])
        if not m: out.append(lines[i]); i += 1; continue
        j = i + 1
        while j < len(lines) and lines[j] != '}': j += 1
        if j >= len(lines): raise ValueError('unterminated function at line %d' % (i + 1))
        body = lines[i + 1:j]; fa = int(m.group(2), 16)
        drop_b = []; pois_b = []; nd = 0
        for k, l in enumerate(body):
            w = WBL.match(l)
            tl = _target_live(body, k, Lin, callive) if w else None
            if tl is None: drop_b.append(l); pois_b.append(l); continue
            lv, tag = tl
            regs = [(int(a), int(b)) for a, b in WB1.findall(w.group(2))]
            if any(a != b for a, b in regs): raise ValueError('odd write-back: ' + l)
            keep = [r for r, _ in regs if (KEEP >> r) & 1 or (lv >> r) & 1]
            dead = [r for r, _ in regs if r not in keep]
            st['wb_lines'] += 1; st['wb'] += len(regs); st['dropped'] += len(dead); nd += len(dead)
            ind = w.group(1)
            drop_b.append(ind + (' '.join('ctx->gpr[%d] = r%d;' % (r, r) for r in keep) if keep else ';'))
            pois_b.append(ind + ' '.join(('ctx->gpr[%d] = r%d;' % (r, r)) if r in keep else
                                         ('ctx->gpr[%d] = SPU_DWB_POISON(0x%XULL);' % (r, fa << 24 | tag))
                                         for r, _ in regs))
        if not nd:
            out += lines[i:j + 1]; i = j + 1; continue
        st['fn_changed'] += 1
        P = m.group(1); name = '%s_rm_spu_func_%s' % (P, m.group(2))
        if lean:
            out.append(lines[i])
            out += drop_b
            out.append('}')
            i = j + 1
            continue
        live = chk.get(fa, 0); xlive = Lin.get(fa, 0) & ~live
        out.append('__attribute__((noinline)) static void %s_dwb(spu_context* ctx) {' % name)
        out += drop_b
        out.append('}')
        out.append('__attribute__((noinline, cold)) static void %s_dwbv(spu_context* ctx) {' % name)
        out.append('\tSPU_DWB_CHECK(ctx, 0x%XU, 0x%016XULL, 0x%016XULL, 0x%016XULL, 0x%016XULL);'
                   % (fa, live & ((1 << 64) - 1), live >> 64, xlive & ((1 << 64) - 1), xlive >> 64))
        out += pois_b
        out.append('}')
        out.append(lines[i])
        out.append('\tSPU_DWB_ENTRY(%s_dwb, %s_dwbv);' % (name, name))
        out += body
        out.append('}')
        i = j + 1
    if st['fn_changed'] and not lean:
        inc = '#include "spu_rm_dwb.h"   /* spu_merge.py --dwb */'
        k = next((n for n, l in enumerate(out) if l.startswith('#include "spu_rm_')), None)
        if k is None: k = next(n for n, l in enumerate(out) if l.startswith('#include "spu_helpers_vec.h"'))
        out.insert(k, inc)
    return '\n'.join(out), st


def main():
    a = sys.argv[1:]
    for p in [x for x in a if not x.startswith('--')]:
        Lin, callive, info, chk = analyze(p)
        print('%-34s %s' % (os.path.basename(os.path.normpath(p)), ' '.join('%s=%s' % kv for kv in info.items())))


if __name__ == '__main__': main()
