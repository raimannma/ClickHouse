import numpy as np, sys, time, json
from costrata import *

N_INST = 150


def gen_workloads(D, block_rows, seed=1):
    rng = np.random.default_rng(seed)
    N = len(D['EventTime'])
    rr = lambda: int(rng.integers(N))
    WL = {}
    v = lambda c, i: D[c][i].item()
    # Fixed ClickBench predicates (no CounterID; primary key not involved)
    WL['CB AdvEngineID<>0'] = [[('AdvEngineID', 'ne', 0, None)]]
    WL['CB SearchPhrase<>\'\''] = [[('HasSearchPhrase', 'eq', 1, None)]]
    WL['CB UserID=435090932899640449'] = [[('UserID', 'eq', 435090932899640449, None)]]
    WL['CB SearchEngineID<>0 AND SearchPhrase<>\'\''] = [[('SearchEngineID', 'ne', 0, None), ('HasSearchPhrase', 'eq', 1, None)]]
    WL['CB IsRefresh=0 AND DontCountHits=0'] = [[('IsRefresh', 'eq', 0, None), ('DontCountHits', 'eq', 0, None)]]
    WL['CB TraficSourceID IN(-1,6) AND RefererHash=X'] = [[('TraficSourceID', 'in', [-1, 6], None), ('RefererHash', 'eq', 3594120000172545465, None)]]
    WL['CB URLHash=X AND IsRefresh=0'] = [[('URLHash', 'eq', 2868770270353813622, None), ('IsRefresh', 'eq', 0, None)]]

    def inst(f):
        return [f() for _ in range(N_INST)]

    def p_user():
        i = rr(); return [('UserID', 'eq', v('UserID', i), None)]
    WL['P1 UserID=x'] = inst(p_user)

    def p_user_time():
        i = rr(); t0 = v('EventTime', i) // 86400 * 86400 + int(rng.integers(24)) * 3600
        return [('UserID', 'eq', v('UserID', i), None), ('EventTime', 'range', t0, t0 + 3599)]
    WL['P2 UserID=x AND EventTime in 1h'] = inst(p_user_time)

    def p_ip_url():
        b = int(rng.integers(N // block_rows)); i = b * block_rows + int(rng.integers(block_rows)); j = b * block_rows + int(rng.integers(block_rows))
        return [('ClientIP', 'eq', v('ClientIP', i), None), ('URLHash', 'eq', v('URLHash', j), None)]
    WL['P3 ClientIP=x AND URLHash=y (same block, indep rows)'] = inst(p_ip_url)

    def p_region_res():
        i = rr(); return [('RegionID', 'eq', v('RegionID', i), None), ('ResolutionWidth', 'range', 1900, 10000)]
    WL['P4 RegionID=r AND ResolutionWidth>=1900'] = inst(p_region_res)

    q = np.quantile(D['FetchTiming'], [0.99, 0.999, 0.9999])
    WL['P5 FetchTiming>=p99.9'] = [[('FetchTiming', 'range', int(q[1]), 1 << 31)]]
    WL['P5b FetchTiming>=p99.99'] = [[('FetchTiming', 'range', int(q[2]), 1 << 31)]]

    qs = np.quantile(D['SendTiming'], 0.999)
    WL['P6 SendTiming>=p99.9 AND IsMobile=1'] = [[('SendTiming', 'range', int(qs), 1 << 31), ('IsMobile', 'eq', 1, None)]]

    def p_res():
        i = rr(); a = v('ResolutionWidth', i); c = v('WindowClientWidth', i)
        return [('ResolutionWidth', 'range', a - 10, a + 10), ('WindowClientHeight', 'range', v('WindowClientHeight', i) - 10, v('WindowClientHeight', i) + 10)]
    WL['P7 ResolutionWidth~a AND WindowClientHeight~b'] = inst(p_res)

    def p_sp():
        i = rr(); return [('SearchPhraseHash', 'eq', v('SearchPhraseHash', i), None), ('SearchEngineID', 'eq', v('SearchEngineID', i), None)]
    WL['P8 SearchPhrase=x AND SearchEngineID=y'] = inst(p_sp)

    def p_time():
        i = rr(); t0 = v('EventTime', i) - 300
        return [('EventTime', 'range', t0, t0 + 600)]
    WL['P9 EventTime in 10min'] = inst(p_time)

    def p_adv_region():
        i = rr(); return [('AdvEngineID', 'eq', int(rng.choice([2, 3, 4, 13, 27])), None), ('RegionID', 'eq', v('RegionID', i), None)]
    WL['P10 AdvEngineID=a AND RegionID=r'] = inst(p_adv_region)

    def p_users_res():
        ids = [v('UserID', rr()) for _ in range(10)]
        return [('UserID', 'in', ids, None), ('ResolutionWidth', 'range', 1900, 10000)]
    WL['P11 UserID IN(10) AND ResolutionWidth>=1900'] = inst(p_users_res)

    def p_url_refresh():
        i = rr(); return [('URLHash', 'eq', v('URLHash', i), None), ('IsRefresh', 'eq', 1, None)]
    WL['P12 URLHash=x AND IsRefresh=1'] = inst(p_url_refresh)

    def p_user_absent():
        return [('UserID', 'eq', int(rng.integers(1, 1 << 62)), None)]
    WL['P13 UserID=absent'] = inst(p_user_absent)

    def p_ip_user():
        b = int(rng.integers(N // block_rows)); i = b * block_rows + int(rng.integers(block_rows)); j = b * block_rows + int(rng.integers(block_rows))
        return [('UserID', 'eq', v('UserID', i), None), ('URLHash', 'eq', v('URLHash', j), None)]
    WL['P14 UserID=x AND URLHash=y (same block, indep rows)'] = inst(p_ip_user)
    return WL


def run(D, cfgs, block_rows, wl_filter=None, fpr=0.025, fpr_eq=None):
    """cfgs: list of (label, factory) - each index is built, evaluated and freed in turn"""
    import gc
    B = Baselines(D, block_rows)
    WL = gen_workloads(D, block_rows)
    WL = {k: v for k, v in WL.items() if not wl_filter or any(f in k for f in wl_filter)}
    res, cache = {}, {}
    for name, insts in WL.items():
        tot = {}
        cache[name] = []
        for preds in insts:
            o = oracle(D, preds, block_rows)
            mm = B.read(preds, 'minmax')
            cache[name].append((o, mm))
            tot['oracle'] = tot.get('oracle', 0) + o.sum()
            kinds = [('minmax', 'minmax', fpr), ('bloom', 'bloom', fpr), ('exact1d', 'exact1d', fpr)]
            if fpr_eq:
                kinds.append(('bloom_eqbytes', 'bloom', fpr_eq))
            for lbl, kind, f in kinds:
                r = B.read(preds, kind, f)
                assert (r | ~o).all(), (kind, preds)
                tot[lbl] = tot.get(lbl, 0) + r.sum()
        res[name] = tot
    sizes = {}
    for lbl, factory in cfgs:
        idx = factory()
        sizes[lbl] = idx.size_model()
        for name, insts in WL.items():
            tot = res[name]
            for preds, (o, mm) in zip(insts, cache[name]):
                r = idx.costrata_read(preds)
                assert (r | ~o).all(), (lbl, preds)  # zero false negatives
                tot[lbl] = tot.get(lbl, 0) + r.sum()
                tot[lbl + '+mm'] = tot.get(lbl + '+mm', 0) + (r & mm).sum()
        del idx
        gc.collect()
    out = {}
    for name, insts in WL.items():
        n = len(insts) * B.nb
        out[name] = {k: float(v) / n for k, v in res[name].items()}
    return out, sizes


def skip_of_empty(r):
    """fraction of blocks without matches that a method skips"""
    o = r['oracle']
    return {k: (1 - v) / (1 - o) if o < 1 else float('nan') for k, v in r.items() if k != 'oracle'}


def print_table(res, cols):
    print(f"{'workload':58s} {'oracle':>7s} " + ' '.join(f'{c:>10s}' for c in cols))
    for name, r in res.items():
        print(f'{name:58s} {r["oracle"]:7.3f} ' + ' '.join(f'{r[c]:10.3f}' for c in cols))
