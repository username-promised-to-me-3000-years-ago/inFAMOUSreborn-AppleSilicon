#!/usr/bin/env python3
"""spu_hopk.py -- Apple (FPS, SPU job code): drop dead write-backs at local hops of the region-merged twin.

spu_merge.py's local hop is
    ctx->gpr[a] = ra; ctx->gpr[b] = rb; ...;                  (SPU_RC_FLUSH: the piece's dirty registers)
    if (SPU_HOP_LOCAL(ctx, 0xXu)) goto loc_m<T>;
    { ctx->pc = 0xX; g_spu_trampoline_fn = F_T; return; }      (gate failed: leave through the trampoline)
Mac lean profile 12-05: stores to ctx->gpr are ~17 % of the samples of the merged functions, most of them these
write-backs (a hop in a big loop writes back 30-60 registers, many from stack spill slots).

A write-back of rN at a hop to T is dead on the local path when T's code, from loc_m<T> on, assigns rN on every path
(straight code and branches on register locals only) before anything can read ctx->gpr: no call, no exit, no hop, no ctx access other
than an LS read/write (spu_ls_read128/spu_ls_write128 use the function's LS base, never ctx->gpr). T then makes rN
dirty again, so T's own write-backs (or a later hop's, by the same rule) store the newer value before any reader.
Such a write-back moves behind the hop:
    ctx->gpr[a] = ra; ...;                                    (the rest)
    if (SPU_HOP_LOCAL(ctx, 0xXu)) { SPU_HOPK(ctx->gpr[b] = SPU_HOPK_V(rb); ...); goto loc_m<T>; }
    ctx->gpr[b] = rb; ...;                                    (trampoline path: as before)
    { ctx->pc = 0xX; ... return; }
SPU_HOPK (spu_rm_hopk.h) runs its statements only when the run-time switch is not on (SPU_RM_HOPK=0: the old
stores; SPU_RM_HOPK_VERIFY=1: stores a poison value instead, so a missed reader shows up). Guest results do not
change: every value a reader of ctx->gpr can see is the same.

Used by spu_merge.py --hopk (test argument: its own output file). Standalone: spu_hopk.py --stats <rm.c>...
"""
import re, sys

FN = re.compile(r'^void \w+_spu_func_[0-9A-F]{8}\(spu_context\* ctx\) \{$')
LABEL = re.compile(r'^\s*(loc_\w+):\s*;?\s*$')
HOP = re.compile(r'^(\s*)if \(SPU_HOP_LOCAL\(ctx, (0x[0-9A-Fa-f]+u)\)\) goto (loc_m[0-9A-F]{8});\s*$')
TRAMP = re.compile(r'^\s*\{ ctx->pc = 0x[0-9A-Fa-f]+; g_spu_trampoline_fn = \w+; return; \}\s*$')
WB = re.compile(r'ctx->gpr\[(\d+)\] = r(\d+);')
ASSIGN = re.compile(r'^\s*r(\d+) = (.*);\s*$')
LSWR = re.compile(r'^\s*spu_ls_write128\(ctx, (.*)\);\s*$')
NOP = re.compile(r'^\s*(/\*[^*]*\*/\s*)?;\s*$')
IDENT_CALL = re.compile(r'\b([A-Za-z_]\w*)\s*\(')

def _pure_expr(e):
    """an expression of SPU register locals and helper ops that cannot read ctx->gpr"""
    e2 = e.replace('spu_ls_read128(ctx,', 'spu_ls_read128(')
    if 'ctx' in e2 or '->' in e2 or '=' in e2 or ';' in e2 or '?' in e2: return False
    for m in IDENT_CALL.finditer(e2):
        if not m.group(1).startswith('spu_'): return False
        if m.group(1) in ('spu_rdch', 'spu_wrch', 'spu_rchcnt', 'spu_stop', 'spu_halt', 'spu_link'): return False
    return True

GOTO = re.compile(r'^\s*(?:if \((.*)\) )?goto (loc_\w+);\s*$')
COND_OK = re.compile(r'^[\sr0-9._uif\[\]!=<>&|()x0-9A-Fa-f+-]*$')

def kill_set(body, start, labels, memo, busy=None):
    """registers that every path from body[start] assigns before anything can read ctx->gpr. Pure conditional
    branches (conditions on register locals only) are followed: both ways must assign the register."""
    if start in memo: return memo[start]
    busy = busy if busy is not None else set()
    if start in busy: return set()          # a loop back to a point on this walk: nothing more assumed
    busy.add(start)
    k = set(); i = start; res = None
    while i < len(body) and res is None:
        l = body[i]; i += 1
        if LABEL.match(l) or NOP.match(l): continue
        m = ASSIGN.match(l)
        if m and _pure_expr(m.group(2)): k.add(int(m.group(1))); continue
        m = LSWR.match(l)
        if m and _pure_expr(m.group(1)): continue
        m = GOTO.match(l)
        if m and m.group(2) in labels and (m.group(1) is None or (COND_OK.match(m.group(1)) and 'ctx' not in m.group(1))):
            kt = kill_set(body, labels[m.group(2)] + 1, labels, memo, busy)
            if m.group(1) is None: res = k | kt
            else: res = k | (kt & kill_set(body, i, labels, memo, busy))
            break
        res = k
    if res is None: res = k
    busy.discard(start)
    memo[start] = res
    return res

def wb_line(l):
    """-> [(gpr index, reg)] when l is exactly a write-back line, else None"""
    s = l.strip()
    if s == ';': return []
    items = WB.findall(s)
    if not items or WB.sub('', s).strip(' ;') != '': return None
    if any(a != b for a, b in items): return None
    return [int(a) for a, _ in items]

def process_fn(body, st):
    labels = {}
    for i, l in enumerate(body):
        m = LABEL.match(l)
        if m: labels[m.group(1)] = i
    ks = {}
    out = list(body)
    for i, l in enumerate(body):
        m = HOP.match(l)
        if not m or i == 0 or i + 1 >= len(body) or not TRAMP.match(body[i + 1]): continue
        regs = wb_line(body[i - 1])
        if regs is None: continue
        t = m.group(3)
        if t not in labels: continue
        if (int(m.group(2)[:-1], 16) & 0x3fffc) == 0: continue   # hop to LS 0: spu_tlc_fast may run spu_ls0_job_end
        if t not in ks: ks[t] = kill_set(body, labels[t] + 1, labels, {})
        mv = [r for r in regs if r in ks[t]]
        st['hops'] += 1; st['wb'] += len(regs); st['moved'] += len(mv)
        if not mv: continue
        st['hops_changed'] += 1
        ind = m.group(1)
        keep = [r for r in regs if r not in ks[t]]
        out[i - 1] = ind + (' '.join('ctx->gpr[%d] = r%d;' % (r, r) for r in keep) if keep else ';')
        out[i] = '%sif (SPU_HOP_LOCAL(ctx, %s)) { SPU_HOPK(%s); goto %s; }' % (
            ind, m.group(2), ' '.join('ctx->gpr[%d] = SPU_HOPK_V(r%d);' % (r, r) for r in mv), t)
        out[i + 1] = ind + ' '.join('ctx->gpr[%d] = r%d;' % (r, r) for r in mv) + '\n' + body[i + 1]
    return out

def process(src, st=None):
    st = st if st is not None else dict(hops=0, wb=0, moved=0, hops_changed=0)
    lines = src.split('\n'); out = []; i = 0
    while i < len(lines):
        if FN.match(lines[i]):
            j = i + 1
            while lines[j] != '}': j += 1
            out.append(lines[i]); out += process_fn(lines[i + 1:j], st); out.append('}'); i = j + 1
        else:
            out.append(lines[i]); i += 1
    res = '\n'.join(out)
    if st['hops_changed']:
        res = re.sub(r'^(#include "spu_xfk\.h"[^\n]*)$', r'\1\n#include "spu_rm_hopk.h"   /* spu_hopk.py */', res, count=1, flags=re.M)
        if 'spu_rm_hopk.h' not in res: raise ValueError('spu_hopk: no spu_xfk.h include')
    return res, st

def process_hotl(src):
    """spu_merge.py --hotl: functions with lifted calls keep the SPU hot block pointer in a local (spu_rm_hotl.h)"""
    lines = src.split('\n'); out = []; i = 0; nf = nc = 0
    while i < len(lines):
        if FN.match(lines[i]):
            j = i + 1
            while lines[j] != '}': j += 1
            body = lines[i + 1:j]
            if any('spu_drain_call(ctx, ' in l for l in body):
                nf += 1
                out.append(lines[i]); out.append('\tSPU_HL_DECL;')
                for l in body:
                    nc += l.count('spu_drain_call(ctx, ')
                    out.append(l.replace('spu_drain_call(ctx, ', 'SPU_DRAIN_CALL_HL(ctx, '))
            else:
                out.append(lines[i]); out += body
            out.append('}'); i = j + 1
        else:
            out.append(lines[i]); i += 1
    res = '\n'.join(out)
    if nf:
        res = re.sub(r'^(#include "spu_xfk\.h"[^\n]*)$', r'\1\n#include "spu_rm_hotl.h"   /* spu_merge.py --hotl */', res, count=1, flags=re.M)
        if 'spu_rm_hotl.h' not in res: raise ValueError('hotl: no spu_xfk.h include')
    return res, dict(hotl_fns=nf, hotl_calls=nc)

def process_hdl(src):
    """spu_merge.py --hdl: lifted call brackets store host_depth from the function-entry value (spu_rm_hdl.h)"""
    lines = src.split('\n'); out = []; i = 0; nf = nc = 0
    while i < len(lines):
        if FN.match(lines[i]):
            j = i + 1
            while lines[j] != '}': j += 1
            body = lines[i + 1:j]
            if any('ctx->host_depth++;' in l for l in body):
                nf += 1
                out.append(lines[i]); out.append('\tSPU_HD_DECL;')
                for l in body:
                    a, b = l.count('ctx->host_depth++;'), l.count('ctx->host_depth--;')
                    # one bracket per line, ++ before --, no other host_depth use, no label inside it
                    if a != b or a > 1 or l.count('host_depth') != a + b:
                        raise ValueError('hdl: unexpected host_depth use: ' + l.strip()[:200])
                    if a:
                        if l.index('ctx->host_depth++;') > l.index('ctx->host_depth--;'): raise ValueError('hdl: -- before ++')
                        mid = l[l.index('ctx->host_depth++;'):l.index('ctx->host_depth--;')]
                        if re.search(r'\bloc_m\w+:', mid): raise ValueError('hdl: label inside a call bracket')
                        nc += 1
                        l = l.replace('ctx->host_depth++;', 'SPU_HD_IN(ctx);').replace('ctx->host_depth--;', 'SPU_HD_OUT(ctx);')
                    out.append(l)
            else:
                out.append(lines[i]); out += body
            out.append('}'); i = j + 1
        else:
            out.append(lines[i]); i += 1
    res = '\n'.join(out)
    if nf:
        res = re.sub(r'^(#include "spu_xfk\.h"[^\n]*)$', r'\1\n#include "spu_rm_hdl.h"   /* spu_merge.py --hdl */', res, count=1, flags=re.M)
        if 'spu_rm_hdl.h' not in res: raise ValueError('hdl: no spu_xfk.h include')
    return res, dict(hdl_fns=nf, hdl_calls=nc)

if __name__ == '__main__':
    tot = dict(hops=0, wb=0, moved=0, hops_changed=0)
    for p in [a for a in sys.argv[1:] if not a.startswith('--')]:
        st = dict(hops=0, wb=0, moved=0, hops_changed=0)
        process(open(p, encoding='utf-8', errors='surrogateescape').read(), st)
        for k in tot: tot[k] += st[k]
        print('%-70s %s' % (p[-70:], ' '.join('%s=%d' % kv for kv in st.items())))
    print('total', ' '.join('%s=%d' % kv for kv in tot.items()))
