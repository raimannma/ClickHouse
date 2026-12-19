import sys, json, time
from bench import *
layout, br = sys.argv[1], int(sys.argv[2])
names = sys.argv[3].split(',')
D = load({'ck': 'hits_cols.parquet', 'time': 'hits_cols_time.parquet'}[layout])
LEX = ['IsRefresh', 'AdvEngineID', 'IsMobile', 'SearchEngineID', 'TraficSourceID', 'ResolutionWidth', 'WindowClientHeight']
CFG = {
  'tree': dict(),                                   # paper default: split tree over all numeric+lowcard
  'tree_nocb': dict(codebook=False),                # exact masks (no LUT9 coarsening)
  'tree_ovf': dict(overflow=True),
  'tree_k0': dict(k_out=0),
  'clique': dict(split_cols=['ResolutionWidth','WindowClientHeight','EventTime','SendTiming','IsMobile','IsRefresh','AdvEngineID']),
  'hash_region': dict(stratify='hash', hash_col='RegionID'),
  'hash_user': dict(stratify='hash', hash_col='UserID'),
  'hash_url': dict(stratify='hash', hash_col='URLHash'),
  'sort_time': dict(stratify='sortcol', hash_col='EventTime'),
  'rowpos': dict(stratify='rowpos'),
  'tree_p7': dict(split_cols=['ResolutionWidth', 'WindowClientHeight'], codebook=False),
  'lex_p7': dict(stratify='multi', codebook=False, strats=[('lex', ['ResolutionWidth', 'WindowClientHeight'], 64)]),
  'tree_k0': dict(k_out=0),
  'tree_k16': dict(k_out=16),
  'lex': dict(stratify='multi', codebook=False, strats=[('lex', LEX, 64)]),
  'hr_lex': dict(stratify='multi', codebook=False, strats=[('hash', 'RegionID', 32), ('lex', LEX, 32)]),
  'hr_tree': dict(stratify='multi', codebook=False, strats=[('hash', 'RegionID', 32), ('tree', NUMERIC + LOWCARD, 32)]),
  'hr_hu': dict(stratify='multi', codebook=False, strats=[('hash', 'RegionID', 32), ('hash', 'URLHash', 32)]),
  'hr_nocb': dict(stratify='hash', hash_col='RegionID', codebook=False),
}
def fac(n):
    def f():
        t = time.time()
        idx = Index(D, Config(block_rows=br, layout=layout, **CFG[n]))
        print(n, 'build/load', round(time.time() - t, 1), flush=True)
        return idx
    return f
import os
res, colsizes = run(D, [(n, fac(n)) for n in names], br, fpr_eq=0.0003, wl_filter=os.environ.get('WL', '').split(',') if os.environ.get('WL') else None)
sizes = {n: sum(v.values()) for n, v in colsizes.items()}
cols = ['minmax', 'bloom', 'bloom_eqbytes', 'exact1d'] + [x for n in names for x in (n, n + '+mm')]
print_table(res, cols)
print('index MB', {n: round(float(s) / 1e6, 2) for n, s in sizes.items()})
for n, v in colsizes.items():
    print(n, {c: round(float(x) / 1e6, 3) for c, x in v.items() if c in HIGHCARD})
json.dump({'res': {k: {a: float(b) for a, b in v.items()} for k, v in res.items()}, 'sizes': sizes, 'colsizes': {n: {c: float(x) for c, x in v.items()} for n, v in colsizes.items()}}, open(f'results_{layout}_{br}_{sys.argv[3].replace(",", "-")}.json', 'w'), indent=1)
