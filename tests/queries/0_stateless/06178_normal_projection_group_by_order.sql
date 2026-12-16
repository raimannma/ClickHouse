SET enable_parallel_replicas = 0;
SET optimize_use_projections = 1;
SET optimize_use_implicit_projections = 0;
SET prefer_optimize_projection = 0;
SET force_optimize_projection = 0;
SET force_primary_key_reverse_order = 0;
SET optimize_projection_group_by_order_ratio = 0.25;
SET use_query_condition_cache = 0;
SET use_skip_indexes = 0;

-- 1. Normal projection helps GROUP BY (when optimize_aggregation_in_order = 1)
DROP TABLE IF EXISTS t_proj_helps;
CREATE TABLE t_proj_helps
(
    a UInt64,
    b UInt64,
    ts DateTime,
    v UInt64,
    PROJECTION p_b (SELECT a, b, ts, v ORDER BY b),
    PROJECTION p_ts (SELECT a, b, ts, v ORDER BY ts)
)
ENGINE = MergeTree
ORDER BY a
SETTINGS index_granularity = 100, index_granularity_bytes = 0, min_bytes_for_wide_part = 0, add_minmax_index_for_numeric_columns = 0, auto_statistics_types = '';

INSERT INTO t_proj_helps
SELECT
    number,
    number % 500,
    toDateTime('2025-01-01 00:00:00') + (number % 86400),
    number % 100
FROM numbers(10000);
OPTIMIZE TABLE t_proj_helps FINAL;

SELECT '-- 2a. No filter, GROUP BY b: projection chosen iff optimize_aggregation_in_order = 1';
SELECT count() > 0 FROM (EXPLAIN SELECT b, sum(v) FROM t_proj_helps GROUP BY b SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%ReadFromMergeTree (p_b)%';
SELECT count() > 0 FROM (EXPLAIN PIPELINE SELECT b, sum(v) FROM t_proj_helps GROUP BY b SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%AggregatingInOrderTransform%';
SELECT count() > 0 FROM (EXPLAIN SELECT b, sum(v) FROM t_proj_helps GROUP BY b SETTINGS optimize_aggregation_in_order = 0) WHERE explain LIKE '%ReadFromMergeTree (p_b)%';

SELECT '-- 2b. Non-selective filter (equal marks), GROUP BY b: projection chosen iff optimize_aggregation_in_order = 1';
SELECT count() > 0 FROM (EXPLAIN SELECT b, sum(v) FROM t_proj_helps WHERE v < 1000 GROUP BY b SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%ReadFromMergeTree (p_b)%';
SELECT count() > 0 FROM (EXPLAIN SELECT b, sum(v) FROM t_proj_helps WHERE v < 1000 GROUP BY b SETTINGS optimize_aggregation_in_order = 0) WHERE explain LIKE '%ReadFromMergeTree (p_b)%';

SELECT '-- 2c. Monotonic GROUP BY expression matches projection sorting key';
SELECT count() > 0 FROM (EXPLAIN SELECT toStartOfHour(ts) AS h, sum(v) FROM t_proj_helps GROUP BY h SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%ReadFromMergeTree (p_ts)%';
SELECT count() > 0 FROM (EXPLAIN PIPELINE SELECT toStartOfHour(ts) AS h, sum(v) FROM t_proj_helps GROUP BY h SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%AggregatingInOrderTransform%';

SELECT '-- 2d. Combined GROUP BY + ORDER BY + LIMIT selects projection and returns exact results';
SELECT count() > 0 FROM (EXPLAIN SELECT b, sum(v) FROM t_proj_helps GROUP BY b ORDER BY b LIMIT 5 SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%ReadFromMergeTree (p_b)%';
SELECT b, sum(v) FROM t_proj_helps GROUP BY b ORDER BY b LIMIT 5 SETTINGS optimize_aggregation_in_order = 1;
SELECT b, sum(v) FROM t_proj_helps GROUP BY b ORDER BY b LIMIT 5 SETTINGS optimize_use_projections = 0;

SELECT '-- 2e. Multi-key prefix improvement: projection (a, b) beats base (a, v) for GROUP BY a, b at equal marks';
DROP TABLE IF EXISTS t_prefix;
CREATE TABLE t_prefix
(
    a UInt64,
    b UInt64,
    v UInt64,
    PROJECTION p_ab (SELECT a, b, v ORDER BY (a, b))
)
ENGINE = MergeTree
ORDER BY (a, v)
SETTINGS index_granularity = 100, index_granularity_bytes = 0, min_bytes_for_wide_part = 0, add_minmax_index_for_numeric_columns = 0, auto_statistics_types = '';

INSERT INTO t_prefix SELECT number % 10, number % 100, number FROM numbers(10000);
OPTIMIZE TABLE t_prefix FINAL;

SELECT count() > 0 FROM (EXPLAIN SELECT a, b, sum(v) FROM t_prefix GROUP BY a, b SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%ReadFromMergeTree (p_ab)%';
SELECT count() > 0 FROM (EXPLAIN SELECT a, b, sum(v) FROM t_prefix GROUP BY a, b SETTINGS optimize_aggregation_in_order = 0) WHERE explain LIKE '%ReadFromMergeTree (p_ab)%';

-- 3. Base-table GROUP BY sort-order protection (both optimize_aggregation_in_order = 1 and 0)
DROP TABLE IF EXISTS t_base_sorted;
CREATE TABLE t_base_sorted
(
    k UInt64,
    y UInt64,
    v UInt64,
    PROJECTION p_y (SELECT k, y, v ORDER BY y)
)
ENGINE = MergeTree
ORDER BY k
SETTINGS index_granularity = 100, index_granularity_bytes = 0, min_bytes_for_wide_part = 0, add_minmax_index_for_numeric_columns = 0, auto_statistics_types = '';

INSERT INTO t_base_sorted SELECT number % 1000, 100 + (number * 7919) % 10000, number % 100 FROM numbers(10000);
OPTIMIZE TABLE t_base_sorted FINAL;

SELECT '-- 3a. Low-selectivity filter (80% marks > 0.25): base table protected for both aio=1 and aio=0';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_base_sorted WHERE y < 8100 GROUP BY k SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';
SELECT count() > 0 FROM (EXPLAIN PIPELINE SELECT k, sum(v) FROM t_base_sorted WHERE y < 8100 GROUP BY k SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%AggregatingInOrderTransform%';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_base_sorted WHERE y < 8100 GROUP BY k SETTINGS optimize_aggregation_in_order = 0) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';

SELECT '-- 3b. ratio = 1.0 disables protection; force_optimize_projection = 1 overrides protection';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_base_sorted WHERE y < 8100 GROUP BY k SETTINGS optimize_aggregation_in_order = 1, optimize_projection_group_by_order_ratio = 1.0) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_base_sorted WHERE y < 8100 GROUP BY k SETTINGS optimize_aggregation_in_order = 1, force_optimize_projection = 1) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';

SELECT '-- 3c. High-selectivity filter (10% marks <= 0.25): projection chosen for both aio=1 and aio=0';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_base_sorted WHERE y < 1100 GROUP BY k SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_base_sorted WHERE y < 1100 GROUP BY k SETTINGS optimize_aggregation_in_order = 0) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';

SELECT '-- 3d. ratio = 0.0 keeps base table on non-empty projection, but still picks 0-mark projection';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_base_sorted WHERE y < 1100 GROUP BY k SETTINGS optimize_aggregation_in_order = 1, optimize_projection_group_by_order_ratio = 0.0) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_base_sorted WHERE y = 5 GROUP BY k SETTINGS optimize_aggregation_in_order = 1, optimize_projection_group_by_order_ratio = 0.0) WHERE explain LIKE '%ReadFromPreparedSource (p_y)%';

SELECT '-- 3f. Setting range validation';
SELECT k, sum(v) FROM t_base_sorted WHERE y < 8000 GROUP BY k SETTINGS optimize_projection_group_by_order_ratio = -0.1; -- { serverError BAD_ARGUMENTS }
SELECT k, sum(v) FROM t_base_sorted WHERE y < 8000 GROUP BY k SETTINGS optimize_projection_group_by_order_ratio = 1.5; -- { serverError BAD_ARGUMENTS }

SELECT '-- 3e. Fixed leading sorting key column: base table ORDER BY (a, k) with WHERE a = 1 protects GROUP BY k';
DROP TABLE IF EXISTS t_fixed_base;
CREATE TABLE t_fixed_base
(
    a UInt64,
    k UInt64,
    y UInt64,
    v UInt64,
    PROJECTION p_y (SELECT a, k, y, v ORDER BY y)
)
ENGINE = MergeTree
ORDER BY (a, k)
SETTINGS index_granularity = 100, index_granularity_bytes = 0, min_bytes_for_wide_part = 0, add_minmax_index_for_numeric_columns = 0, auto_statistics_types = '';

INSERT INTO t_fixed_base SELECT 1, number % 1000, (number * 7919) % 10000, number % 100 FROM numbers(10000);
OPTIMIZE TABLE t_fixed_base FINAL;

SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_fixed_base WHERE a = 1 AND y < 8000 GROUP BY k SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_fixed_base WHERE a = 1 AND y < 8000 GROUP BY k SETTINGS optimize_aggregation_in_order = 0) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';

-- 4. Multiple candidate projections: projection preserving GROUP BY order wins over unsorted projection with slightly fewer raw marks
DROP TABLE IF EXISTS t_multi;
CREATE TABLE t_multi
(
    k UInt64,
    y UInt64,
    v UInt64,
    PROJECTION p_y (SELECT k, y, v ORDER BY y),
    PROJECTION p_ky (SELECT k, y, v ORDER BY (k, y))
)
ENGINE = MergeTree
ORDER BY k
SETTINGS index_granularity = 100, index_granularity_bytes = 0, min_bytes_for_wide_part = 0, add_minmax_index_for_numeric_columns = 0, auto_statistics_types = '';

INSERT INTO t_multi SELECT number % 10, (number * 7919) % 10000, number % 100 FROM numbers(10000);
OPTIMIZE TABLE t_multi FINAL;

SELECT '-- 4. p_ky preserves GROUP BY k and beats both base table and p_y (whose 50% marks > 0.25 threshold)';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_multi WHERE y < 5000 GROUP BY k SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%ReadFromMergeTree (p_ky)%';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_multi WHERE y < 5000 GROUP BY k SETTINGS optimize_aggregation_in_order = 0) WHERE explain LIKE '%ReadFromMergeTree (p_ky)%';

-- 5. Partially materialized projection cannot deliver optimizeAggregationInOrder (UnionStep)
DROP TABLE IF EXISTS t_partial;
CREATE TABLE t_partial
(
    a UInt64,
    b UInt64,
    v UInt64
)
ENGINE = MergeTree
ORDER BY a
SETTINGS index_granularity = 100, index_granularity_bytes = 0, min_bytes_for_wide_part = 0, add_minmax_index_for_numeric_columns = 0, auto_statistics_types = '';

SYSTEM STOP MERGES t_partial;
INSERT INTO t_partial SELECT number, number % 500, number % 100 FROM numbers(5000);
ALTER TABLE t_partial ADD PROJECTION p_b (SELECT a, b, v ORDER BY b);
INSERT INTO t_partial SELECT number + 5000, number % 500, number % 100 FROM numbers(5000);

SELECT '-- 5. Partially materialized projection is not picked for GROUP BY order alone; after materializing all parts it is';
SELECT count() > 0 FROM (EXPLAIN SELECT b, sum(v) FROM t_partial GROUP BY b SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%ReadFromMergeTree (p_b)%';
SYSTEM START MERGES t_partial;
ALTER TABLE t_partial MATERIALIZE PROJECTION p_b SETTINGS mutations_sync = 1;
SELECT count() > 0 FROM (EXPLAIN SELECT b, sum(v) FROM t_partial GROUP BY b SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%ReadFromMergeTree (p_b)%';

-- 6. EXPLAIN WHATIF stays in sync with optimizer decisions
DROP TABLE IF EXISTS t_whatif_base;
CREATE TABLE t_whatif_base
(
    k UInt64,
    y UInt64,
    v UInt64
)
ENGINE = MergeTree
ORDER BY k
SETTINGS index_granularity = 100, index_granularity_bytes = 0, min_bytes_for_wide_part = 0, add_minmax_index_for_numeric_columns = 0, auto_statistics_types = '';
INSERT INTO t_whatif_base SELECT number % 1000, (number * 7919) % 10000, number % 100 FROM numbers(10000);
OPTIMIZE TABLE t_whatif_base FINAL;

SELECT '-- 6a. EXPLAIN WHATIF: base-table GROUP BY order protection';
CREATE HYPOTHETICAL PROJECTION p_y ON t_whatif_base (SELECT k, y, v ORDER BY y);
SELECT replaceRegexpAll(trim(explain), '\\s+', ' ')
FROM (EXPLAIN WHATIF SELECT k, sum(v) FROM t_whatif_base WHERE y < 8000 GROUP BY k SETTINGS optimize_aggregation_in_order = 1)
WHERE match(explain, '^ +(status|verdict|reason):');
SELECT replaceRegexpAll(trim(explain), '\\s+', ' ')
FROM (EXPLAIN WHATIF SELECT k, sum(v) FROM t_whatif_base WHERE y < 1000 GROUP BY k SETTINGS optimize_aggregation_in_order = 1)
WHERE match(explain, '^ +(status|verdict|reason):');
SELECT replaceRegexpAll(trim(explain), '\\s+', ' ')
FROM (EXPLAIN WHATIF SELECT k, sum(v) FROM t_whatif_base WHERE y < 8000 GROUP BY k SETTINGS optimize_aggregation_in_order = 1, prefer_optimize_projection = 1)
WHERE match(explain, '^ +(status|verdict|reason):');

SELECT '-- 6b. EXPLAIN WHATIF: projection serves GROUP BY order with no filter';
SELECT replaceRegexpAll(trim(explain), '\\s+', ' ')
FROM (EXPLAIN WHATIF SELECT y, sum(v) FROM t_whatif_base GROUP BY y SETTINGS optimize_aggregation_in_order = 1)
WHERE match(explain, '^ +(status|verdict|reason):');
SELECT replaceRegexpAll(trim(explain), '\\s+', ' ')
FROM (EXPLAIN WHATIF SELECT y, sum(v) FROM t_whatif_base GROUP BY y SETTINGS optimize_aggregation_in_order = 0)
WHERE match(explain, '^ +(status|verdict|reason):');

DROP TABLE t_proj_helps;
DROP TABLE t_prefix;
DROP TABLE t_base_sorted;
DROP TABLE t_fixed_base;
DROP TABLE t_multi;
DROP TABLE t_partial;
DROP TABLE t_whatif_base;
