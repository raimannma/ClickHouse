"""Summarize results JSON: fraction of blocks read, and share of the conjunction gap (exact1d - oracle) closed."""
import json, sys

for path in sys.argv[1:]:
    J = json.load(open(path))
    res, sizes = J['res'], J['sizes']
    methods = [m for m in next(iter(res.values())).keys() if m not in ('oracle',)]
    print(f'\n### {path}')
    print('index size MB: ' + ', '.join(f'{k}={v / 1e6:.1f}' for k, v in sizes.items()))
    show = ['bloom', 'bloom_eqbytes', 'exact1d'] + [m for m in methods if m.endswith('+mm')]
    print(f"| workload | oracle | " + ' | '.join(show) + ' |')
    print('|' + '---|' * (len(show) + 2))
    gaps = {m: [] for m in show}
    for name, r in res.items():
        print(f'| {name} | {r["oracle"]:.3f} | ' + ' | '.join(f'{r[m]:.3f}' for m in show) + ' |')
        g = r['exact1d'] - r['oracle']
        if g > 0.005:
            for m in show:
                gaps[m].append((r['exact1d'] - r[m]) / g)
    print('| mean share of conjunction gap closed (workloads with gap>0.005) | | ' +
          ' | '.join(f'{100 * sum(v) / len(v):.0f}%' if v else '-' for m, v in gaps.items()) + ' |')
