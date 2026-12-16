SET enable_parallel_replicas = 0;
SET optimize_use_projections = 1;
SET optimize_use_implicit_projections = 0;
SET prefer_optimize_projection = 0;
SET force_optimize_projection = 0;
SET force_primary_key_reverse_order = 0;
SET optimize_projection_group_by_order_ratio = 0.25;
SET use_query_condition_cache = 0;
SET use_skip_indexes = 0;

-- 1. Core GROUP BY sort-order selection, base-table protection, and multi-candidate ranking
DROP TABLE IF EXISTS t_gb;
CREATE TABLE t_gb
(
    k UInt64,
    y UInt64,
    v UInt64,
    PROJECTION p_y (SELECT k, y, v ORDER BY y),
    PROJECTION p_ky (SELECT k, y, v ORDER BY (k, y))
)
ENGINE = MergeTree
ORDER BY k
SETTINGS index_granularity = 20, index_granularity_bytes = 0, min_bytes_for_wide_part = 0, add_minmax_index_for_numeric_columns = 0, auto_statistics_types = '';

INSERT INTO t_gb SELECT number % 10, (number * 7919) % 2000, number % 100 FROM numbers(2000);
OPTIMIZE TABLE t_gb FINAL;

SELECT '-- 1a. Projection helps GROUP BY (no filter / equal marks) iff optimize_aggregation_in_order = 1';
SELECT count() > 0 FROM (EXPLAIN SELECT y, sum(v) FROM t_gb GROUP BY y SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';
SELECT count() > 0 FROM (EXPLAIN PIPELINE SELECT y, sum(v) FROM t_gb GROUP BY y SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%AggregatingInOrderTransform%';
SELECT count() > 0 FROM (EXPLAIN SELECT y, sum(v) FROM t_gb GROUP BY y SETTINGS optimize_aggregation_in_order = 0) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';
SELECT count() > 0 FROM (EXPLAIN SELECT y, sum(v) FROM t_gb WHERE v < 1000 GROUP BY y SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';
SELECT count() > 0 FROM (EXPLAIN SELECT y, sum(v) FROM t_gb WHERE v < 1000 GROUP BY y SETTINGS optimize_aggregation_in_order = 0) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';

SELECT '-- 1b. Base-table GROUP BY protection above ratio (both aio=1 and aio=0), vs selective below ratio';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_gb WHERE y < 1600 GROUP BY k SETTINGS preferred_optimize_projection_name = 'p_y', optimize_aggregation_in_order = 1) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';
SELECT count() > 0 FROM (EXPLAIN PIPELINE SELECT k, sum(v) FROM t_gb WHERE y < 1600 GROUP BY k SETTINGS preferred_optimize_projection_name = 'p_y', optimize_aggregation_in_order = 1) WHERE explain LIKE '%AggregatingInOrderTransform%';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_gb WHERE y < 1600 GROUP BY k SETTINGS preferred_optimize_projection_name = 'p_y', optimize_aggregation_in_order = 0) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_gb WHERE y < 200 GROUP BY k SETTINGS preferred_optimize_projection_name = 'p_y', optimize_aggregation_in_order = 1) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_gb WHERE y < 200 GROUP BY k SETTINGS preferred_optimize_projection_name = 'p_y', optimize_aggregation_in_order = 0) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';

SELECT '-- 1c. Ratio overrides (1.0, 0.0), force_optimize_projection, and range validation';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_gb WHERE y < 1600 GROUP BY k SETTINGS preferred_optimize_projection_name = 'p_y', optimize_aggregation_in_order = 1, optimize_projection_group_by_order_ratio = 1.0) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_gb WHERE y < 1600 GROUP BY k SETTINGS preferred_optimize_projection_name = 'p_y', optimize_aggregation_in_order = 1, force_optimize_projection = 1) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_gb WHERE y < 200 GROUP BY k SETTINGS preferred_optimize_projection_name = 'p_y', optimize_aggregation_in_order = 1, optimize_projection_group_by_order_ratio = 0.0) WHERE explain LIKE '%ReadFromMergeTree (p_y)%';
SELECT k, sum(v) FROM t_gb WHERE y < 1600 GROUP BY k SETTINGS optimize_projection_group_by_order_ratio = -0.1; -- { serverError BAD_ARGUMENTS }
SELECT k, sum(v) FROM t_gb WHERE y < 1600 GROUP BY k SETTINGS optimize_projection_group_by_order_ratio = 1.5; -- { serverError BAD_ARGUMENTS }

SELECT '-- 1d. Multi-candidate ranking: p_ky preserves GROUP BY k and beats both base table and p_y';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_gb WHERE y < 1000 GROUP BY k SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%ReadFromMergeTree (p_ky)%';
SELECT count() > 0 FROM (EXPLAIN SELECT k, sum(v) FROM t_gb WHERE y < 1000 GROUP BY k SETTINGS optimize_aggregation_in_order = 0) WHERE explain LIKE '%ReadFromMergeTree (p_ky)%';

-- 2. Partial materialization (UnionStep blocks optimizeAggregationInOrder) and multi-key prefix improvement
DROP TABLE IF EXISTS t_partial;
CREATE TABLE t_partial
(
    a UInt64,
    b UInt64,
    v UInt64
)
ENGINE = MergeTree
ORDER BY (a, v)
SETTINGS index_granularity = 20, index_granularity_bytes = 0, min_bytes_for_wide_part = 0, add_minmax_index_for_numeric_columns = 0, auto_statistics_types = '';

SYSTEM STOP MERGES t_partial;
INSERT INTO t_partial SELECT number % 10, number % 100, number FROM numbers(1000);
ALTER TABLE t_partial ADD PROJECTION p_ab (SELECT a, b, v ORDER BY (a, b));
INSERT INTO t_partial SELECT number % 10, number % 100, number + 1000 FROM numbers(1000);

SELECT '-- 2. Partially materialized projection skipped; once materialized, (a, b) beats base (a, v) iff aio=1';
SELECT count() > 0 FROM (EXPLAIN SELECT a, b, sum(v) FROM t_partial GROUP BY a, b SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%ReadFromMergeTree (p_ab)%';
SYSTEM START MERGES t_partial;
ALTER TABLE t_partial MATERIALIZE PROJECTION p_ab SETTINGS mutations_sync = 1;
SELECT count() > 0 FROM (EXPLAIN SELECT a, b, sum(v) FROM t_partial GROUP BY a, b SETTINGS optimize_aggregation_in_order = 1) WHERE explain LIKE '%ReadFromMergeTree (p_ab)%';
SELECT count() > 0 FROM (EXPLAIN SELECT a, b, sum(v) FROM t_partial GROUP BY a, b SETTINGS optimize_aggregation_in_order = 0) WHERE explain LIKE '%ReadFromMergeTree (p_ab)%';

-- 3. EXPLAIN WHATIF synchronization
DROP TABLE IF EXISTS t_whatif;
CREATE TABLE t_whatif
(
    k UInt64,
    y UInt64,
    v UInt64
)
ENGINE = MergeTree
ORDER BY k
SETTINGS index_granularity = 20, index_granularity_bytes = 0, min_bytes_for_wide_part = 0, add_minmax_index_for_numeric_columns = 0, auto_statistics_types = '';

INSERT INTO t_whatif SELECT number % 100, (number * 7919) % 2000, number % 100 FROM numbers(2000);
OPTIMIZE TABLE t_whatif FINAL;

SELECT '-- 3. EXPLAIN WHATIF verdicts for GROUP BY protection and GROUP BY order benefit';
CREATE HYPOTHETICAL PROJECTION p_y ON t_whatif (SELECT k, y, v ORDER BY y);
SELECT replaceRegexpAll(trim(explain), '\\s+', ' ')
FROM (EXPLAIN WHATIF SELECT k, sum(v) FROM t_whatif WHERE y < 1600 GROUP BY k SETTINGS optimize_aggregation_in_order = 1)
WHERE match(explain, '^ +(status|verdict|reason):');
SELECT replaceRegexpAll(trim(explain), '\\s+', ' ')
FROM (EXPLAIN WHATIF SELECT k, sum(v) FROM t_whatif WHERE y < 200 GROUP BY k SETTINGS optimize_aggregation_in_order = 1)
WHERE match(explain, '^ +(status|verdict|reason):');
SELECT replaceRegexpAll(trim(explain), '\\s+', ' ')
FROM (EXPLAIN WHATIF SELECT k, sum(v) FROM t_whatif WHERE y < 1600 GROUP BY k SETTINGS optimize_aggregation_in_order = 1, prefer_optimize_projection = 1)
WHERE match(explain, '^ +(status|verdict|reason):');
SELECT replaceRegexpAll(trim(explain), '\\s+', ' ')
FROM (EXPLAIN WHATIF SELECT y, sum(v) FROM t_whatif GROUP BY y SETTINGS optimize_aggregation_in_order = 1)
WHERE match(explain, '^ +(status|verdict|reason):');
SELECT replaceRegexpAll(trim(explain), '\\s+', ' ')
FROM (EXPLAIN WHATIF SELECT y, sum(v) FROM t_whatif GROUP BY y SETTINGS optimize_aggregation_in_order = 0)
WHERE match(explain, '^ +(status|verdict|reason):');

DROP TABLE t_gb;
DROP TABLE t_partial;
DROP TABLE t_whatif;
