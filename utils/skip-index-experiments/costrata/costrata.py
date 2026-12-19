"""
Prototype of the CoStrata data-skipping index (virtual 64-strata co-stratification + outlier slots,
per-column stratum masks AND-ed across predicates) and baseline 1D indexes, evaluated on the
physical granule layout of the ClickBench `hits` table stored with the ClickBench sort key.
"""
import numpy as np
import pyarrow.parquet as pq
import os, sys, time, pickle, hashlib
from multiprocessing import Pool

W = 64
FULL = np.uint64(0xFFFFFFFFFFFFFFFF)

# ---------------------------------------------------------------------------------------------
# Column roles
NUMERIC = ['EventTime', 'ClientEventTime', 'ResolutionWidth', 'ResolutionHeight', 'WindowClientWidth',
           'WindowClientHeight', 'SendTiming', 'DNSTiming', 'ConnectTiming', 'ResponseStartTiming',
           'ResponseEndTiming', 'FetchTiming', 'Age', 'Income', 'ParamPrice']
LOWCARD = ['AdvEngineID', 'SearchEngineID', 'TraficSourceID', 'IsRefresh', 'DontCountHits', 'IsLink',
           'IsDownload', 'IsMobile', 'OS', 'Sex', 'HasSearchPhrase', 'HTTPError', 'UserAgent']
HIGHCARD = ['UserID', 'ClientIP', 'URLHash', 'RefererHash', 'RegionID', 'SearchPhraseHash']
ALL = NUMERIC + LOWCARD + HIGHCARD


def load(path='hits_cols.parquet'):
    t = pq.read_table(path, columns=list(set(ALL + ['CounterID', 'EventDate'])))
    D = {c: t.column(c).to_numpy() for c in t.column_names}
    for c, a in D.items():
        DTYPES[c] = a.dtype
    return D


DTYPES = {}


def enc(col, vals):
    """encode query constants with the column's type"""
    vals = np.atleast_1d(np.array(vals, dtype=object))
    dt = DTYPES[col]
    if dt.kind in 'iu':
        info = np.iinfo(dt)
        vals = np.array([min(max(int(x), info.min), info.max) for x in vals], dtype=dt)
    else:
        vals = vals.astype(dt)
    return to_ordered_u64(vals)


def feat(a):
    """precision-safe float feature for split decisions (shift by min before converting)"""
    a = np.asarray(a)
    if a.dtype.kind == 'f':
        return a.astype(np.float64)
    u = to_ordered_u64(a)
    return (u - u.min()).astype(np.float64) if len(u) else u.astype(np.float64)


def to_ordered_u64(a):
    """order-preserving bijection to uint64 (signed ints / floats)"""
    a = np.asarray(a)
    if a.dtype.kind == 'u':
        return a.astype(np.uint64)
    if a.dtype.kind == 'i':
        return (a.astype(np.int64).view(np.uint64) ^ np.uint64(1 << 63))
    if a.dtype.kind == 'f':
        u = a.astype(np.float64).view(np.uint64)
        neg = (u >> np.uint64(63)).astype(bool)
        return np.where(neg, ~u, u | np.uint64(1 << 63))
    if a.dtype.kind == 'b':
        return a.astype(np.uint64)
    raise TypeError(a.dtype)


# ---------------------------------------------------------------------------------------------
# Stratification (split tree + outlier quarantine)

def detect_outliers(cols_num, k_out):
    """robust IQR fences; returns indices of up to k_out rows with highest outlier score"""
    if k_out == 0:
        return np.empty(0, dtype=np.int64)
    n = len(cols_num[0])
    score = np.zeros(n)
    for x in cols_num:
        x = x.astype(np.float64)
        q05, q25, q75, q95 = np.percentile(x, [5, 25, 75, 95])
        iqr = q75 - q25
        if iqr <= 0:
            iqr = (q95 - q05) / 2
        if iqr <= 0:
            iqr = max(abs(q75), 1.0) * 1e-9 + 1e-12
        lo, hi = q25 - 3 * iqr, q75 + 3 * iqr
        s = np.maximum(lo - x, x - hi) / iqr
        score = np.maximum(score, s)
    cand = np.nonzero(score > 0)[0]
    if len(cand) > k_out:
        cand = cand[np.argsort(-score[cand])[:k_out]]
    return np.sort(cand)


def split_tree(feats, cat_flags, rows, rng, n_leaves=W, sample=256, maxgap_frac=0.12):
    """Recursive top-down split of `rows` into n_leaves leaves. Returns leaf id per row of `rows` (DFS order)."""
    leaf = np.zeros(len(rows), dtype=np.int16)
    gspan = []
    for j, f in enumerate(feats):
        v = f[rows]
        gspan.append(float(len(np.unique(v))) if cat_flags[j] else float(v.max() - v.min()) if len(v) else 0.0)

    def span(j, v):
        if len(v) == 0:
            return 0.0
        return float(len(np.unique(v))) if cat_flags[j] else float(v.max() - v.min())

    def rec(idx, k, base):
        # idx: positions into rows
        if k == 1 or len(idx) <= 1:
            leaf[idx] = base
            return
        s = idx if len(idx) <= sample else rng.choice(idx, sample, replace=False)
        best = None
        n = len(s)
        for j, f in enumerate(feats):
            if gspan[j] <= 0:
                continue
            v = f[rows[s]]
            cands = []
            if cat_flags[j]:
                vals, cnt = np.unique(v, return_counts=True)
                if len(vals) < 2:
                    continue
                order = np.argsort(-cnt)
                left, lsum = [], 0
                for o in order:  # greedy balanced partition
                    if lsum + cnt[o] <= n / 2 or not left:
                        left.append(vals[o]); lsum += cnt[o]
                cands.append(('cat', np.array(left)))
            else:
                vs = np.sort(v)
                if vs[0] == vs[-1]:
                    continue
                med = vs[n // 2]
                if med == vs[0]:
                    med = vs[vs > vs[0]][0]
                cands.append(('lt', med))
                gaps = np.diff(vs.astype(np.float64))
                gi = int(np.argmax(gaps))
                if gaps[gi] > maxgap_frac * (float(vs[-1]) - float(vs[0])):
                    cands.append(('lt', vs[gi + 1]))
            for kind, thr in cands:
                m = np.isin(v, thr) if kind == 'cat' else (v < thr)
                nl = int(m.sum())
                if nl == 0 or nl == n:
                    continue
                gain = 0.0
                for jj, ff in enumerate(feats):
                    if gspan[jj] <= 0:
                        continue
                    vv = ff[rows[s]]
                    sp = span(jj, vv)
                    gain += (sp - (nl / n) * span(jj, vv[m]) - ((n - nl) / n) * span(jj, vv[~m])) / gspan[jj]
                wl = nl / n
                gain *= 0.4 + 0.6 * 2 * min(wl, 1 - wl)
                if best is None or gain > best[0]:
                    best = (gain, j, kind, thr)
        if best is None:
            # nothing to split on: split arbitrarily by position to keep strata balanced
            half = len(idx) // 2
            kl = k // 2
            rec(idx[:half], kl, base)
            rec(idx[half:], k - kl, base + kl)
            return
        _, j, kind, thr = best
        v = feats[j][rows[idx]]
        m = np.isin(v, thr) if kind == 'cat' else (v < thr)
        L, R = idx[m], idx[~m]
        wl = len(L) / len(idx)
        kl = int(round(k * wl))
        kl = min(max(kl, 1), k - 1)
        if len(L) == 0 or len(R) == 0:
            half = len(idx) // 2
            L, R = idx[:half], idx[half:]
            kl = k // 2
        rec(L, kl, base)
        rec(R, k - kl, base + kl)

    rec(np.arange(len(rows)), n_leaves, 0)
    return leaf


# ---------------------------------------------------------------------------------------------
# Codebook coarsening for W-Fuse (LUT9: 1-hot, dyadic subtrees, nibble pairs, octant bitmap, FULL)

def _build_codebook():
    codes = []
    for w in range(64):
        codes.append(1 << w)
    for size in (2, 4, 8, 16, 32):
        for start in range(0, 64, size):
            codes.append(((1 << size) - 1) << start)
    for a in range(16):
        for b in range(a + 1, 16):
            codes.append((0xF << (4 * a)) | (0xF << (4 * b)))
    # reserved octant complements
    for o in range(8):
        codes.append(0xFFFFFFFFFFFFFFFF ^ (0xFF << (8 * o)))
    codes.append(0xFFFFFFFFFFFFFFFF)  # (254 overflow handled separately) 255 FULL
    for b in range(256):
        m = 0
        for o in range(8):
            if b >> o & 1:
                m |= 0xFF << (8 * o)
        codes.append(m)
    return np.array(codes, dtype=np.uint64)


CODEBOOK = _build_codebook()
CODEBOOK_POP = np.array([bin(int(c)).count('1') for c in CODEBOOK])


def coarsen_masks(masks, overflow=False):
    """map each exact 64-bit mask to the minimum-weight codebook superset (vectorized)."""
    masks = np.asarray(masks, dtype=np.uint64)
    out = np.full(len(masks), FULL, dtype=np.uint64)
    best = np.full(len(masks), 65)
    for c, p in zip(CODEBOOK, CODEBOOK_POP):
        ok = (masks & ~c) == 0
        upd = ok & (p < best)
        out[upd] = c
        best[upd] = p
    if overflow:
        pop = popcount64(masks)
        esc = (pop >= 5) & (pop <= 36) & (best - pop >= 16)
        out[esc] = masks[esc]
        return out, esc
    return out, np.zeros(len(masks), dtype=bool)


def popcount64(x):
    x = np.asarray(x, dtype=np.uint64)
    return np.unpackbits(x.view(np.uint8).reshape(-1, 8), axis=1).sum(axis=1)


def hash64(*arrs):
    h = np.full(len(arrs[0]), np.uint64(0x9E3779B97F4A7C15))
    for a in arrs:
        x = np.asarray(a).astype(np.uint64)
        h ^= x + np.uint64(0x9E3779B97F4A7C15) + (h << np.uint64(6)) + (h >> np.uint64(2))
        h ^= h >> np.uint64(33); h *= np.uint64(0xff51afd7ed558ccd); h ^= h >> np.uint64(33)
        h *= np.uint64(0xc4ceb9fe1a85ec53); h ^= h >> np.uint64(33)
    return h


# ---------------------------------------------------------------------------------------------
# Block-level build

class Config:
    def __init__(self, block_rows=8192, k_out=8, split_cols=None, qse_bits=8, stratify='tree', hash_col=None,
                 overflow=False, codebook=True, layout='ck', strats=None, qse_linear=False):
        self.layout = layout
        if qse_linear:
            self.qse_linear = True
        if strats is not None:
            self.strats = strats  # list of (kind, col, width); widths sum to 64
        self.block_rows = block_rows
        self.k_out = k_out
        self.split_cols = split_cols if split_cols is not None else NUMERIC + LOWCARD
        self.qse_bits = qse_bits
        self.stratify = stratify  # 'tree' | 'hash' | 'rowpos' | 'sortcol'
        self.hash_col = hash_col
        self.overflow = overflow
        self.codebook = codebook

    def key(self):
        return hashlib.md5(repr(sorted((k, v) for k, v in self.__dict__.items() if k != 'strats' or v is not None)).encode()).hexdigest()[:10]


_D = None


def _init(d):
    global _D
    _D = d


def build_block(args):
    b, lo, hi, cfg = args
    D = _D
    rng = np.random.default_rng(b)
    n = hi - lo
    rows = np.arange(n)
    num_feats = [feat(D[c][lo:hi]) for c in cfg.split_cols]
    cat_flags = [c in LOWCARD for c in cfg.split_cols]
    numeric_only = [f for f, cf in zip(num_feats, cat_flags) if not cf]
    out = detect_outliers(numeric_only, cfg.k_out) if numeric_only else np.empty(0, dtype=np.int64)
    inl = np.setdiff1d(rows, out)
    leaf = np.full(n, -1, dtype=np.int16)
    if cfg.stratify == 'tree':
        leaf[inl] = split_tree(num_feats, cat_flags, inl, rng)
    elif cfg.stratify == 'hash':
        leaf[inl] = (hash64(D[cfg.hash_col][lo:hi][inl]) % np.uint64(W)).astype(np.int16)
    elif cfg.stratify == 'rowpos':
        leaf[inl] = (np.arange(len(inl)) * W // max(len(inl), 1)).astype(np.int16)
    elif cfg.stratify == 'sortcol':
        v = to_ordered_u64(D[cfg.hash_col][lo:hi][inl])
        order = np.argsort(v, kind='stable')
        r = np.empty(len(inl), dtype=np.int64); r[order] = np.arange(len(inl))
        leaf[inl] = (r * W // max(len(inl), 1)).astype(np.int16)
    leaves = [leaf]
    if cfg.stratify == 'multi':
        leaves = []
        base = 0
        for kind, col, width in cfg.strats:
            lf = np.full(n, -1, dtype=np.int16)
            if kind == 'hash':
                lf[inl] = (hash64(D[col][lo:hi][inl]) % np.uint64(width)).astype(np.int16)
            elif kind == 'rowpos':
                lf[inl] = (np.arange(len(inl)) * width // max(len(inl), 1)).astype(np.int16)
            elif kind == 'sortcol':
                v = to_ordered_u64(D[col][lo:hi][inl])
                order = np.argsort(v, kind='stable')
                r = np.empty(len(inl), dtype=np.int64); r[order] = np.arange(len(inl))
                lf[inl] = (r * width // max(len(inl), 1)).astype(np.int16)
            elif kind == 'lex':
                keys = [to_ordered_u64(D[c][lo:hi][inl]) for c in reversed(col)]
                order = np.lexsort(keys)
                r = np.empty(len(inl), dtype=np.int64); r[order] = np.arange(len(inl))
                lf[inl] = (r * width // max(len(inl), 1)).astype(np.int16)
            elif kind == 'tree':
                cols = col
                feats = [feat(D[c][lo:hi]) for c in cols]
                lf[inl] = split_tree(feats, [c in LOWCARD for c in cols], inl, rng, n_leaves=width)
            lf[inl] += base
            base += width
            leaves.append(lf)
        leaf = leaves[0]
    outslot = np.full(n, -1, dtype=np.int16)
    outslot[out] = np.arange(len(out))

    res = {'leaf_count': sum(np.bincount(lf[inl], minlength=W) for lf in leaves), 'n_out': len(out)}
    bit = np.zeros(n, dtype=np.uint64)
    for lf in leaves:
        bit[inl] |= np.left_shift(np.uint64(1), lf[inl].astype(np.uint64))
    obit = np.zeros(n, dtype=np.uint64)
    obit[out] = np.left_shift(np.uint64(1), outslot[out].astype(np.uint64))
    # numeric: per stratum min/max (ordered u64), outlier exact values
    qse = {}
    for c in NUMERIC:
        v = to_ordered_u64(D[c][lo:hi])
        mn = np.full(W, np.iinfo(np.uint64).max, dtype=np.uint64)
        mx = np.zeros(W, dtype=np.uint64)
        for lf in leaves:
            np.minimum.at(mn, lf[inl], v[inl])
            np.maximum.at(mx, lf[inl], v[inl])
        ov = np.full(16, 0, dtype=np.uint64)
        ov[:len(out)] = v[out]
        qse[c] = (mn, mx, ov, v.min(), v.max())
    res['qse'] = qse
    # keyed: exact masks per distinct value
    keyed = {}
    for c in LOWCARD + HIGHCARD:
        v = to_ordered_u64(D[c][lo:hi])
        u, inv = np.unique(v, return_inverse=True)
        m = np.zeros(len(u), dtype=np.uint64)
        np.bitwise_or.at(m, inv, bit)
        om = np.zeros(len(u), dtype=np.uint64)
        np.bitwise_or.at(om, inv, obit)
        keyed[c] = (u, m, om)
    res['keyed'] = keyed
    return b, res


class Index:
    """All blocks of one configuration, flattened into searchable arrays."""

    def __init__(self, D, cfg, procs=4, cache_dir='cache'):
        self.cfg = cfg
        N = len(D['EventTime'])
        br = cfg.block_rows
        self.bounds = [(i, s, min(s + br, N)) for i, s in enumerate(range(0, N, br))]
        self.nb = len(self.bounds)
        os.makedirs(cache_dir, exist_ok=True)
        cpath = f'{cache_dir}/{cfg.key()}.pkl'
        if os.path.exists(cpath):
            with open(cpath, 'rb') as f:
                blocks = pickle.load(f)
        else:
            t0 = time.time()
            with Pool(procs, initializer=_init, initargs=(D,)) as p:
                blocks = dict(p.map(build_block, [(b, lo, hi, cfg) for b, lo, hi in self.bounds], chunksize=4))
            self.build_time = time.time() - t0
            with open(cpath, 'wb') as f:
                pickle.dump(blocks, f, protocol=4)
        self._flatten(blocks)

    def _flatten(self, blocks):
        cfg = self.cfg
        nb = self.nb
        self.qse = {}
        for c in NUMERIC:
            mn = np.stack([blocks[b]['qse'][c][0] for b in range(nb)])
            mx = np.stack([blocks[b]['qse'][c][1] for b in range(nb)])
            ov = np.stack([blocks[b]['qse'][c][2] for b in range(nb)])
            bmin = np.array([blocks[b]['qse'][c][3] for b in range(nb)], dtype=np.uint64)
            bmax = np.array([blocks[b]['qse'][c][4] for b in range(nb)], dtype=np.uint64)
            nonempty = np.stack([blocks[b]['leaf_count'] > 0 for b in range(nb)])
            if cfg.qse_bits and getattr(cfg, 'qse_linear', False) and DTYPES[c].kind == 'f':
                # linear quantization in the value domain (floats), outward rounding
                Q = (1 << cfg.qse_bits) - 1
                dec = lambda u: np.where((u >> np.uint64(63)) == 0, (~u).view(np.float64), (u & ~np.uint64(1 << 63)).view(np.float64))
                fmn, fmx = dec(mn), dec(mx)
                ilo = np.where(nonempty, fmn, np.inf).min(axis=1)[:, None]
                ihi = np.where(nonempty, fmx, -np.inf).max(axis=1)[:, None]
                sp = np.maximum(ihi - ilo, 1e-300)
                a = np.floor((fmn - ilo) / sp * Q); z = np.ceil((fmx - ilo) / sp * Q)
                qlo = np.nextafter(ilo + a * sp / Q, -np.inf); qhi = np.nextafter(ilo + z * sp / Q, np.inf)
                qlo = np.minimum(qlo, fmn); qhi = np.maximum(qhi, fmx)  # guard against fp rounding
                mn = np.where(nonempty, to_ordered_u64(qlo), mn); mx = np.where(nonempty, to_ordered_u64(qhi), mx)
            elif cfg.qse_bits:
                # outward quantization relative to inlier anchor [lo, hi]
                Q = (1 << cfg.qse_bits) - 1
                ilo = np.where(nonempty, mn, np.iinfo(np.uint64).max).min(axis=1)
                ihi = np.where(nonempty, mx, 0).max(axis=1)
                span = (ihi - ilo).astype(object)
                qmn = np.zeros_like(mn); qmx = np.zeros_like(mx)
                for b in range(nb):  # exact integer arithmetic
                    sp = int(span[b]); l = int(ilo[b])
                    for w in range(W):
                        if not nonempty[b, w]:
                            continue
                        if sp == 0:
                            qmn[b, w] = l; qmx[b, w] = l; continue
                        a = (int(mn[b, w]) - l) * Q // sp
                        z = -((-(int(mx[b, w]) - l) * Q) // sp)
                        # dequantize outward
                        qmn[b, w] = l + a * sp // Q
                        qmx[b, w] = l + (-((-z * sp) // Q))
                mn, mx = qmn, qmx
            self.qse[c] = (mn, mx, ov, nonempty, bmin, bmax)
        self.n_out = np.array([blocks[b]['n_out'] for b in range(nb)])
        self.keyed = {}
        for c in LOWCARD + HIGHCARD:
            ks, bs, ms, oms = [], [], [], []
            for b in range(nb):
                u, m, om = blocks[b]['keyed'][c]
                ks.append(u); bs.append(np.full(len(u), b, dtype=np.int32)); ms.append(m); oms.append(om)
            k = np.concatenate(ks); bb = np.concatenate(bs); m = np.concatenate(ms); om = np.concatenate(oms)
            esc = np.zeros(len(m), dtype=bool)
            if c in HIGHCARD and cfg.codebook:
                m, esc = coarsen_masks(m, cfg.overflow)
            order = np.lexsort((bb, k))
            self.keyed[c] = (k[order], bb[order], m[order], om[order], esc[order])
        self.leaf_count = np.stack([blocks[b]['leaf_count'] for b in range(nb)])

    # -- predicate evaluation: returns (in_mask[nb], out_mask[nb]) ---------------------------
    def pred_masks(self, p, fuse_f=7):
        col, op, a, b2 = p
        nb = self.nb
        if col in NUMERIC and op in ('range', 'eq'):
            lo = enc(col, a)[0]
            hi = enc(col, b2 if op == 'range' else a)[0]
            mn, mx, ov, ne, _, _ = self.qse[col]
            hit = ne & (mx >= lo) & (mn <= hi)
            inm = (hit.astype(np.uint64) << np.arange(W, dtype=np.uint64)).sum(axis=1, dtype=np.uint64)
            # sum of distinct powers of two == OR
            oh = (ov >= lo) & (ov <= hi)
            oh &= np.arange(16)[None, :] < self.n_out[:, None]
            outm = (oh.astype(np.uint64) << np.arange(16, dtype=np.uint64)).sum(axis=1, dtype=np.uint64)
            return inm, outm
        k, bb, m, om, esc = self.keyed[col]
        inm = np.zeros(nb, dtype=np.uint64); outm = np.zeros(nb, dtype=np.uint64)
        if op == 'eq':
            x = enc(col, a)[0]
            l, r = np.searchsorted(k, x, 'left'), np.searchsorted(k, x, 'right')
            inm[bb[l:r]] = m[l:r]; outm[bb[l:r]] = om[l:r]
            if col in HIGHCARD and fuse_f is not None:
                # W-Fuse false positives: absent key -> with prob 2^-f returns a random code
                absent = np.ones(nb, dtype=bool); absent[bb[l:r]] = False
                h = hash64(np.arange(nb), np.full(nb, x))
                fp = absent & ((h & np.uint64((1 << fuse_f) - 1)) == 0)
                code = CODEBOOK[(h >> np.uint64(20)) % np.uint64(len(CODEBOOK))]
                inm[fp] = code[fp]; outm[fp] = np.uint64(0xFFFF)
            return inm, outm
        if op == 'in' and col in HIGHCARD:
            for x in a:  # each key probes the retrieval filter (with its false positives)
                i2, o2 = self.pred_masks((col, 'eq', x, None), fuse_f=fuse_f)
                inm |= i2; outm |= o2
            return inm, outm
        if op in ('range', 'ne', 'in'):
            if col in HIGHCARD and op == 'range':
                # retrieval filter cannot answer ranges -> conservative
                return np.full(nb, FULL), np.full(nb, np.uint64(0xFFFF))
            if op == 'range':
                lo, hi = enc(col, [a, b2])
                sel = (k >= lo) & (k <= hi)
            elif op == 'in':
                sel = np.isin(k, enc(col, a))
            else:
                if col in HIGHCARD:
                    # != on a retrieval filter: only safe if block is known to contain only that value; conservative
                    return np.full(nb, FULL), np.full(nb, np.uint64(0xFFFF))
                sel = k != enc(col, a)[0]
            np.bitwise_or.at(inm, bb[sel], m[sel])
            np.bitwise_or.at(outm, bb[sel], om[sel])
            return inm, outm
        raise ValueError(p)

    def costrata_read(self, preds, **kw):
        inm = np.full(self.nb, FULL); outm = np.full(self.nb, np.uint64(0xFFFF))
        for p in preds:
            a, b = self.pred_masks(p, **kw)
            inm &= a; outm &= b
        if getattr(self.cfg, 'stratify', None) == 'multi':
            # every inlier row is in one stratum of EACH stratification: skip if any group is empty
            keep = np.ones(self.nb, dtype=bool)
            base = 0
            for _, _, width in self.cfg.strats:
                g = np.uint64(((1 << width) - 1) << base)
                keep &= (inm & g) != 0
                base += width
            return keep | (outm != 0)
        return (inm != 0) | (outm != 0)

    # -- storage model (bytes) ----------------------------------------------------------------
    def size_model(self, fuse_bits=16, fuse_overhead=1.075, k_out=None):
        k_out = self.cfg.k_out if k_out is None else k_out
        sz = {}
        qb = self.cfg.qse_bits or 64
        for c in NUMERIC:
            sz[c] = self.nb * (16 + 8 + 2 * W * qb / 8 + k_out * 8)
        for c in LOWCARD:
            k = self.keyed[c][0]
            sz[c] = len(k) * (8 + 8 + k_out / 8)  # value + mask + outlier bits
        for c in HIGHCARD:
            k, bb, m, om, esc = self.keyed[c]
            if self.cfg.codebook:
                sz[c] = len(k) * fuse_bits * fuse_overhead / 8 + esc.sum() * (8 + 3)
            else:
                # exact masks: fingerprint + per stratification min(bitmap, sparse list) bits
                bits = np.full(len(k), 7.0)
                strats = self.cfg.strats if self.cfg.stratify == 'multi' else [(self.cfg.stratify, self.cfg.hash_col, 64)]
                base = 0
                for kind, col, width in strats:
                    g = np.uint64(((1 << width) - 1) << base)
                    pop = popcount64(m & g)
                    if kind == 'hash' and col == c:
                        pass  # stratum is implied by the key hash: no payload
                    else:
                        bits += np.minimum(width, np.maximum(pop, 1) * np.log2(width))
                    base += width
                sz[c] = bits.sum() * fuse_overhead / 8
        return sz


# ---------------------------------------------------------------------------------------------
# Baselines

class Baselines:
    def __init__(self, D, block_rows):
        N = len(D['EventTime'])
        self.starts = np.arange(0, N, block_rows)
        self.nb = len(self.starts)
        self.block_rows = block_rows
        self.mm = {}
        self.sets = {}
        blk = np.arange(N) // block_rows
        for c in ALL:
            v = to_ordered_u64(D[c])
            self.mm[c] = (np.minimum.reduceat(v, self.starts), np.maximum.reduceat(v, self.starts))
            if c in LOWCARD + HIGHCARD:
                u = np.unique(np.stack([blk.astype(np.uint64), v]), axis=1)  # (block, value) pairs
                order = np.lexsort((u[0], u[1]))
                self.sets[c] = (u[1][order], u[0][order].astype(np.int32))
        self.blk = blk

    def minmax_pred(self, p):
        col, op, a, b2 = p
        mn, mx = self.mm[col]
        if op == 'eq':
            x = enc(col, a)[0]
            return (mn <= x) & (mx >= x)
        if op == 'range':
            lo, hi = enc(col, [a, b2])
            return (mx >= lo) & (mn <= hi)
        if op == 'ne':
            x = enc(col, a)[0]
            return ~((mn == x) & (mx == x))
        if op == 'in':
            xs = enc(col, a)
            return ((mn[:, None] <= xs[None, :]) & (mx[:, None] >= xs[None, :])).any(axis=1)
        raise ValueError(p)

    def exact1d_pred(self, p):
        """block-level exact existence of each predicate in isolation (upper bound of any 1D index)"""
        col, op, a, b2 = p
        if col not in self.sets:
            return self.minmax_pred(p)  # numeric ranges: block-level exact == minmax for ranges (convex)
        k, bb = self.sets[col]
        r = np.zeros(self.nb, dtype=bool)
        if op == 'eq':
            x = enc(col, a)[0]
            l, rr = np.searchsorted(k, x, 'left'), np.searchsorted(k, x, 'right')
            r[bb[l:rr]] = True
        elif op == 'range':
            lo, hi = enc(col, [a, b2])
            sel = (k >= lo) & (k <= hi); r[bb[sel]] = True
        elif op == 'in':
            sel = np.isin(k, enc(col, a)); r[bb[sel]] = True
        elif op == 'ne':
            x = enc(col, a)[0]
            sel = k != x; r[bb[sel]] = True
        return r

    def bloom_pred(self, p, fpr):
        col, op, a, b2 = p
        if col in HIGHCARD + LOWCARD and op in ('eq', 'in'):
            ex = self.exact1d_pred(p)
            fp = np.zeros(self.nb, dtype=bool)
            for x in enc(col, a):
                h = hash64(np.arange(self.nb), np.full(self.nb, x), np.full(self.nb, 12345))
                fp |= (h.astype(np.float64) / 2.0 ** 64) < fpr
            return ex | fp
        if col in HIGHCARD and op in ('range', 'ne'):
            return np.ones(self.nb, dtype=bool)
        return self.minmax_pred(p)

    def read(self, preds, kind, fpr=0.025):
        r = np.ones(self.nb, dtype=bool)
        for p in preds:
            if kind == 'minmax':
                r &= self.minmax_pred(p)
            elif kind == 'exact1d':
                r &= self.exact1d_pred(p)
            elif kind == 'bloom':
                r &= self.bloom_pred(p, fpr)
                r &= self.minmax_pred(p)  # bloom + minmax both present
        return r


def row_mask(D, p):
    col, op, a, b2 = p
    v = D[col]
    if op == 'eq':
        return v == a
    if op == 'range':
        return (v >= a) & (v <= b2)
    if op == 'ne':
        return v != a
    if op == 'in':
        return np.isin(v, a)
    raise ValueError(p)


def oracle(D, preds, block_rows):
    m = np.ones(len(D['EventTime']), dtype=bool)
    for p in preds:
        m &= row_mask(D, p)
    starts = np.arange(0, len(m), block_rows)
    return np.logical_or.reduceat(m, starts)
