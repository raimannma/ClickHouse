from bench import *
D = load()
LEX = ['IsRefresh', 'AdvEngineID', 'IsMobile', 'SearchEngineID', 'TraficSourceID', 'ResolutionWidth', 'WindowClientHeight']
idx = Index(D, Config(block_rows=8192, layout='ck', stratify='multi', codebook=False, strats=[('hash', 'RegionID', 32), ('lex', LEX, 32)]))
B = Baselines(D, 8192)
WL = gen_workloads(D, 8192)
for name in ['P1 UserID=x', 'P11 UserID IN(10) AND ResolutionWidth>=1900', 'P12 URLHash=x AND IsRefresh=1', 'P13 UserID=absent', 'P10 AdvEngineID=a AND RegionID=r']:
    row = [name]
    insts = WL[name]
    o = sum(oracle(D, p, 8192).sum() for p in insts); e = sum(B.read(p, 'exact1d').sum() for p in insts)
    for f in [7, 10, 12, 16]:
        r = sum((idx.costrata_read(p, fuse_f=f) & B.read(p, 'minmax')).sum() for p in insts)
        row.append(f'f={f}:{r / len(insts) / B.nb:.4f}')
    print(row, f'oracle {o / len(insts) / B.nb:.4f} exact1d {e / len(insts) / B.nb:.4f}', flush=True)
