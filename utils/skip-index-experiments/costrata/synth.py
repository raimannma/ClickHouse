"""Reproduce the paper's W2A-like scenario: unsorted correlated pair B = A + N(0,15^2) with 4 outliers per block,
off-diagonal empty range queries. Columns substituted into ResolutionWidth/WindowClientHeight of the real table."""
import numpy as np, costrata
from costrata import *
D = load()
N = len(D['EventTime']); br = 4096
rng = np.random.default_rng(7)
A = rng.uniform(0, 10000, N)
B = A + rng.normal(0, 15, N)
for b in range(0, N, br):  # 4 outliers per block
    i = b + rng.choice(min(br, N - b), 4, replace=False)
    A[i] = rng.uniform(-1e6, 1e6, 4); B[i] = rng.uniform(-1e6, 1e6, 4)
D['ResolutionWidth'] = A.astype(np.float64); D['WindowClientHeight'] = B.astype(np.float64)
costrata.DTYPES['ResolutionWidth'] = np.dtype(np.float64); costrata.DTYPES['WindowClientHeight'] = np.dtype(np.float64)
# queries: A in [a, a+200], B in [a+500, a+700]  -> off-diagonal, truly empty except outliers
Q = []
for _ in range(200):
    a = rng.uniform(0, 9000)
    Q.append([('ResolutionWidth', 'range', a, a + 200), ('WindowClientHeight', 'range', a + 500, a + 700)])
Bl = Baselines(D, br)
C = ['ResolutionWidth', 'WindowClientHeight']
for name, cfg in [('paper tree (all cols)', dict()),
                  ('tree on clique, paper QSE (u64-space quant)', dict(split_cols=C)),
                  ('tree on clique, exact envelopes', dict(split_cols=C, qse_bits=0)),
                  ('tree on clique, linear 8-bit QSE', dict(split_cols=C, qse_linear=True)),
                  ('tree on clique, linear QSE, k_out=0', dict(split_cols=C, qse_linear=True, k_out=0)),
                  ('lex (A,B), linear QSE', dict(stratify='multi', codebook=False, split_cols=C, qse_linear=True, strats=[('lex', C, 64)]))]:
    idx = Index(D, Config(block_rows=br, layout='synthW2A', **cfg))
    o_tot = mm_tot = c_tot = 0
    for p in Q:
        o = oracle(D, p, br); mm = Bl.read(p, 'minmax'); c = idx.costrata_read(p)
        assert (c | ~o).all()
        o_tot += o.sum(); mm_tot += mm.sum(); c_tot += c.sum()
    n = len(Q) * Bl.nb
    print(f'{name:28s} oracle_read={o_tot/n:.4f} minmax_read={mm_tot/n:.4f} costrata_read={c_tot/n:.4f}  skip-of-empty: minmax {(1-mm_tot/n)/(1-o_tot/n):.3f} costrata {(1-c_tot/n)/(1-o_tot/n):.3f}', flush=True)
