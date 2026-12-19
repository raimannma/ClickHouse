# CoStrata on ClickBench data: benchmark, weaknesses, improvements

Date: 2026-12-19. This evaluates the multi-column data-skipping index from the paper "CoStrata: Ein ko-stratifizierter virtueller Zeugen- und quantisierter Hüllkurven-Index". It ignores the paper's novelty claims and asks one question: would this work as a skip index for ClickHouse on real data?

## The concept in short

For each index block of `R` rows, the writer splits rows *virtually* (rows are not reordered) into `W = 64` strata using a split tree over all numeric and low-cardinality columns. Up to `K_out` extreme rows go into separate outlier slots. Each column then stores a summary keyed by stratum:

* `QSE` (numeric): 8-bit, outward-quantized min/max per stratum, plus the exact values of the outlier rows.
* `SBM` (low cardinality): a 64-bit stratum mask for each value.
* `W-Fuse` (high cardinality): a static retrieval filter that maps each key to an `f`-bit fingerprint plus a 9-bit code from the codebook (`LUT9`) for its stratum mask.

At query time each predicate becomes a 64-bit mask (plus outlier bits). The masks are AND-ed, and the block is skipped if the result is zero. False negatives are impossible.

## Setup

* Data: ClickBench `hits`, partitions 0–7 of `hits_compatible/athena_partitioned`, 8,000,000 rows. It was loaded into `MergeTree` with the ClickBench key `ORDER BY (CounterID, EventDate, UserID, EventTime, WatchID)` using ClickHouse 27.1 master (`load.sql`).
* Layouts:
  * `ck`: the ClickBench sort key. Each granule holds 1 `CounterID` and 1 day, about 700 distinct `UserID`, and covers the whole day of `EventTime`.
  * `time`: `ORDER BY EventTime`, a log-style layout.
* Block sizes: 8192 rows (`GRANULARITY 1`) and 65536 rows (`GRANULARITY 8`). Blocks are cut from the physical row order (`export.sql`).
* Prototype (`costrata.py`): Python/NumPy, with every part the paper describes: IQR outlier fences with `K_out` slots, a median/max-gap split tree with the span-reduction gain and balance factor, 8-bit outward QSE, exact `SBM` masks, and `W-Fuse` modelled as FPR `2^-f` (an absent key gets a random codebook mask) plus `LUT9` coarsening. Size is modelled at 16 bits × 1.075 per key.
* Baselines, per block:
  * `minmax`;
  * `bloom` = `bloom_filter(0.025)` plus `minmax`;
  * `bloom_eqbytes` = a bloom filter with the same bytes per key as `W-Fuse` (FPR 0.0003);
  * `exact1d` = exact existence of each predicate checked in isolation. This is the upper bound of *any* single-column index;
  * `oracle` = the block truly contains a matching row.
* Validation: the baseline model matches real ClickHouse skip indexes. `minmax(UserID)` reads 68 granules in ClickHouse against about 70 modelled; `bloom_filter(URLHash)` reads 95 against about 100. ClickHouse has 992 adaptive granules against 977 fixed ones in the model. Every query in every run is checked for zero false negatives.
* Workloads (`bench.py`): 7 fixed ClickBench predicates (with `CounterID` removed, because the primary key already handles it) and 14 parametrized families × 150 instances. Values are sampled from real rows. The families include "false conjunctions": both keys are in the block but in different rows.

Metric: the fraction of blocks read (lower is better). "Gap closed" = `(exact1d - X) / (exact1d - oracle)`: the share of the skipping that only a cross-column index can deliver.

## Results

ClickBench layout, 8192-row blocks (ClickHouse default granule). `+mm` means block-level min/max was added (improvement I1 below).

| workload | oracle | bloom | bloom eq. bytes | exact1d | paper CoStrata | CoStrata+mm | hash+lex (improved) | lex on 2 cols |
|---|---|---|---|---|---|---|---|---|
| `UserID = x` | 0.001 | 0.003 | 0.001 | 0.001 | 0.009 | 0.002 | 0.002 | 0.002 |
| `URLHash = X AND IsRefresh = 0` (ClickBench) | 0.078 | 0.103 | 0.078 | 0.078 | 0.086 | 0.086 | 0.086 | 0.086 |
| `RegionID = r AND ResolutionWidth >= 1900` | 0.684 | 0.842 | 0.839 | 0.839 | 0.833 | 0.833 | 0.808 | **0.692** |
| `SendTiming >= p99.9 AND IsMobile = 1` | 0.066 | 0.082 | 0.082 | 0.082 | 0.067 | 0.067 | 0.066 | 0.067 |
| `ResolutionWidth ~ a AND WindowClientHeight ~ b` | 0.729 | 0.938 | 0.938 | 0.938 | 0.929 | 0.929 | 0.933 | 0.897 |
| `AdvEngineID = a AND RegionID = r` | 0.081 | 0.184 | 0.181 | 0.181 | 0.174 | 0.174 | **0.102** | 0.159 |
| `UserID IN (10 ids) AND ResolutionWidth >= 1900` | 0.003 | 0.050 | 0.012 | 0.011 | 0.023 | 0.023 | 0.021 (0.0095 at f=12) | 0.015 |
| `URLHash = x AND IsRefresh = 1` | 0.018 | 0.051 | 0.026 | 0.026 | 0.033 | 0.033 | 0.025 (0.0198 at f=12) | 0.033 |
| mean gap closed | | | −2% | 0% | | −21% | 16% | 15% |
| index size, MB (34 columns) | | | | | | 28.2 | 33.6 | 26.3 |

Mean gap closed for each setup (all from `results/*.json`, produced by `summarize.py`):

| setup | paper tree | paper tree, `K_out=0` | positional sub-zones (no tree) | hash(`RegionID`) | lex | hash+lex |
|---|---|---|---|---|---|---|
| `ck`, 8192 rows | −21% | −28% | −22% | −6% | 13% | 16% |
| `ck`, 65536 rows | 10% | 3% | 13% | 19% | 30% | 36% |
| `time`, 8192 rows | −12% | −14% | −21% | −7% | 25% | 25% |
| `time`, 65536 rows | 10% | 8% | 6% | 26% | 45% | 49% |

Synthetic check against the paper's own best-case scenario (W2A: unsorted `B = A + N(0, 15²)`, 4 outliers per 4096 rows, off-diagonal empty boxes; `synth.py`). Fraction of empty blocks skipped:

| variant | skip |
|---|---|
| paper tree over all columns of the table | 0.0% |
| tree on the clique (A, B), paper's float QSE | 5.9% |
| tree on the clique, exact envelopes | 99.9% |
| tree on the clique, linear 8-bit QSE | 99.4% |
| same, `K_out = 0` | 0.1% |
| virtual lexicographic sort (A, B) | 100% |

The prototype reproduces the mechanism the paper claims, and even beats its 94% on this scenario. The weak results on real data therefore come from the data and from the design choices below, not from a broken implementation.

## Weaknesses

1. **Little headroom on real data at ClickHouse granularity.** On the ClickBench layout, `exact1d` already equals the oracle for most ClickBench predicates. The only gaps are in specific ad-hoc conjunctions (`RegionID AND ResolutionWidth`, `AdvEngineID AND RegionID`, `URLHash AND IsRefresh`, correlated resolution ranges). The paper's big gains (0% → 87–97%) come from synthetic workloads built to have exactly this gap.
2. **The universal split tree is no better than arbitrary positional sub-zones.** Six binary levels cannot partition 28 columns. The gain function spends its splits on wide numeric spans (`EventTime`, timings), so categorical predicates such as `IsRefresh = 1` and `AdvEngineID = 2` light up 60–64 of 64 strata, leaving nothing to intersect. Even in the paper's own synthetic scenario, the tree over all columns skips 0%, against 99.4% when restricted to the correlated pair. The paper's "correlation cliques" (3–6 columns) are what make it work, and choosing them needs the workload.
3. **W-Fuse precision is the main net loss.** With `f = 7` the false-positive rate is 0.78%, which is worse than a bloom filter of the same bytes (0.03%). Point lookups read more than `bloom_filter + minmax`. `IN` lists multiply the error: `UserID IN (10)` reads 2× more blocks than `exact1d`. This is why the paper's design ends up *net negative* (−21%) on the ClickBench layout. A retrieval filter also cannot answer ranges or `!=` on high-cardinality columns, and it keeps no block min/max, which on sorted data beats it for `UserID`.
4. **Outlier slots rarely matter.** `K_out` 0/8/16 makes no difference for heavy-tail ranges alone (`FetchTiming >= p99.9`): the tails are spread over most blocks, so those blocks really do match. The slots help only for a tail range combined with another predicate (`SendTiming >= p99.9 AND IsMobile = 1`, 65536 rows: 0.146 → 0.098, oracle 0.089). They are essential only in the synthetic case.
5. **The float QSE is broken as specified.** The paper quantizes in the order-preserving `uint64` bit-pattern space, which is roughly logarithmic for floats. With 8 bits over a range such as [0, 10000], all values above about 1000 collapse into a few codes. Skipping drops from 99.4% to 5.9%. Integer columns are not affected.
6. **Size.** The index takes 24–47 MB for 34 columns over 8M rows, 3–6% of the 720 MiB table. QSE costs 152–216 B per column per block, about 140× `minmax`, even for columns whose per-stratum envelopes are about the whole block range because the tree did not split on them. `W-Fuse` for `UserID`/`URLHash` takes about 2.2× the size of the real `bloom_filter(0.025)` index (2.9 MB against 1.28 MB, 8.6 MB against 3.8 MB).
7. **Build cost.** The tree evaluates `nodes × d × cuts × d × sample` ≈ 63 × 28 × 2 × 28 × 256 ≈ 25M operations per 8192-row block, about 3K operations per row, during inserts and merges. A hash or lexicographic stratification is O(R) or O(R log R). In the prototype the tree build took 40 s against 17–20 s for hash or positional strata, with all other summaries identical.
8. **The block is still the unit of I/O.** Strata do not reduce reads inside an index block. Larger blocks give more room for conjunction gains, but they also raise the oracle read fraction (`UserID = x`: 0.001 at 8192 rows against 0.009 at 65536).
9. **The LUT9 codebook is minor.** Exact masks were only slightly better (`AdvEngineID AND RegionID`: 0.174 → 0.162).

## Improvements tried

| # | change | effect |
|---|---|---|
| I1 | Keep block-level min/max for keyed columns | Point lookups on sorted data go from worse than bloom to equal to it (`UserID = x`: 0.009 → 0.002) |
| I2 | **Virtual lexicographic sort** of a few low-cardinality/numeric dimension columns instead of the gain-driven tree (`lex`) | Mean gap closed goes from −21…10% to 13…45%. `URLHash = x AND IsRefresh = 1` closes about 90% of the gap on the `time` layout. With the right 2 columns: `RegionID = r AND ResolutionWidth >= 1900` reads 0.692 against oracle 0.684 and `exact1d` 0.839. O(R log R) build |
| I3 | **Hash co-stratification** on the dominant equality key (`hash(RegionID) % 64`) | `AdvEngineID = a AND RegionID = r` closes 76–79% of the gap. That key's mask is implied by its hash, so it needs only a membership filter. This is the smallest variant (24.1 MB against 28.2 MB) |
| I4 | **Two 32-wide stratifications** (hash + lex) in the same 64 bits. Skip if *either* half ANDs to zero | Best all-rounder: 16%, 25%, 36%, 49% mean gap closed across the four setups |
| I5 | `f = 12` fingerprint bits instead of 7 | Removes the false-positive penalty: `UserID IN (10)` 0.021 → 0.0095 (better than `exact1d` 0.0109); `URLHash AND IsRefresh = 1` 0.025 → 0.0198, closing 77% of the gap. Costs +5 bits per key on high-cardinality columns |
| I6 | Linear value-domain quantization for floats, with outward `nextafter` | Restores 99.4% skip on the synthetic case |
| I7 | Drop `K_out` and drop QSE for columns that are not stratified | No measurable loss on ClickBench. Saves about 3 MB per 8M rows (15 × 0.21 MB) |

## Verdict for ClickHouse

* **As specified, CoStrata is not worth a new index type for ClickHouse.** On real ClickBench data it does not beat a bloom filter + `minmax` with the same bytes. Its universal split tree degenerates to positional sub-zones, the outlier quarantine and codebook have marginal effect, the float encoding loses most of its resolution, and the build is expensive.
* **What does work** is the core algebra (64-bit stratum masks AND-ed across predicates, zero false negatives) with a *declared, cheap* stratification. In ClickHouse syntax it could look like `INDEX s (RegionID, AdvEngineID, IsRefresh, ResolutionWidth, URLHash) TYPE stratified(strata = (hash(RegionID), lex(IsRefresh, AdvEngineID, ResolutionWidth)))`, combined with block min/max and ≥ 12-bit fingerprints. On the default ClickBench layout this reads 24–44% fewer granules than any single-column index for the anticipated conjunctions (`AdvEngineID AND RegionID`: 0.181 → 0.102; `URLHash AND IsRefresh`: 0.026 → 0.020), and about the same for everything else. It costs about 4% of the table size.
* That is a narrow, workload-specific benefit, similar in spirit to a projection or secondary sort order but without the data copy. Before committing to C++ work, it should be checked on a real customer workload with many ad-hoc multi-column filters on columns outside the primary key.

## Caveats

* This is a Python model of granule skipping, not a C++ `MergeTreeIndex`. No CPU timings beyond the prototype are given.
* `W-Fuse` is modelled (FPR, codebook, size) rather than built.
* I/O is measured in blocks read, not bytes or latency.
* Real ClickHouse granules are adaptive (992 against the 977 fixed-size blocks used here).
* `LIKE` / n-gram workloads were not tested.

## Reproduce

```bash
# data and binary (S3 is reachable)
for i in 0 1 2 3 4 5 6 7; do curl -sO https://clickhouse-public-datasets.s3.amazonaws.com/hits_compatible/athena_partitioned/hits_$i.parquet; done  # put them in data/
clickhouse local --path chdata --queries-file load.sql
clickhouse local --path chdata --queries-file export.sql   # and the time-ordered variant
pip install numpy pyarrow
python3 run2.py ck 8192 tree,tree_nocb,tree_k0,rowpos,hr_nocb,lex,hr_lex,tree_p7,lex_p7
python3 summarize.py results_*.json
python3 synth.py; python3 fsweep.py
```
