SET enable_parallel_replicas = 0, automatic_parallel_replicas_mode = 0;
SET optimize_use_projections = 1, optimize_use_implicit_projections = 0, optimize_use_projection_filtering = 0;
SET optimize_aggregation_in_order = 1;
SET force_optimize_projection = 0, prefer_optimize_projection = 0, use_query_condition_cache = 0, use_skip_indexes = 0;

CREATE TABLE t_group_by_order_limits
(
    k UInt64,
    y UInt64,
    v UInt64,
    PROJECTION p_y (SELECT * ORDER BY y),
    PROJECTION p_ky (SELECT * ORDER BY (k, y)),
    PROJECTION p_coarse (SELECT * ORDER BY k) WITH SETTINGS (index_granularity = 100)
)
ENGINE = MergeTree ORDER BY k
SETTINGS index_granularity = 20, index_granularity_bytes = 10485760, min_bytes_for_wide_part = 0, add_minmax_index_for_numeric_columns = 0, auto_statistics_types = '';

INSERT INTO t_group_by_order_limits SELECT number % 10, (number * 7919) % 2000, number % 100 FROM numbers(2000);

-- A usable projection must remain available when the base read exceeds the row limit.
SELECT count(), sum(s) FROM
(
    SELECT k, sum(v) AS s FROM t_group_by_order_limits WHERE y < 1600 GROUP BY k
    SETTINGS preferred_optimize_projection_name = 'p_y', max_rows_to_read = 1800, read_overflow_mode = 'throw'
);

-- The coarser projection reads fewer marks without providing the grouping order.
SELECT countIf(explain LIKE '%ReadFromMergeTree (p_coarse)%')
FROM (EXPLAIN SELECT y, sum(v) FROM t_group_by_order_limits GROUP BY y SETTINGS preferred_optimize_projection_name = 'p_coarse');

-- The small hash table fits in cache, so an equal-mark projection is unnecessary.
SELECT countIf(explain LIKE '%ReadFromMergeTree (p_y)%')
FROM (EXPLAIN SELECT y, sum(v) FROM t_group_by_order_limits GROUP BY y
      SETTINGS preferred_optimize_projection_name = 'p_y');

-- Both projections pass the parent comparison. The cheaper one wins.
SELECT countIf(explain LIKE '%ReadFromMergeTree (p_y)%')
FROM (EXPLAIN SELECT k, sum(v) FROM t_group_by_order_limits WHERE y < 100 GROUP BY k);

-- Compare the projection and base reads on a query where mark pruning selects the projection.
SELECT y, sum(v) FROM t_group_by_order_limits WHERE y < 3 GROUP BY y ORDER BY y LIMIT 3 SETTINGS preferred_optimize_projection_name = 'p_y';
SELECT y, sum(v) FROM t_group_by_order_limits WHERE y < 3 GROUP BY y ORDER BY y LIMIT 3 SETTINGS optimize_use_projections = 0;
DROP TABLE t_group_by_order_limits;

CREATE TABLE t_group_by_order_skip
(
    k UInt64,
    y UInt64,
    f UInt8,
    INDEX idx_f f TYPE minmax GRANULARITY 1
)
ENGINE = MergeTree ORDER BY k
SETTINGS index_granularity = 8192, index_granularity_bytes = 0, min_bytes_for_wide_part = 0, add_minmax_index_for_numeric_columns = 0, auto_statistics_types = '';

SYSTEM STOP MERGES t_group_by_order_skip;
INSERT INTO t_group_by_order_skip SELECT number, number % 200000, 0 FROM numbers(3000000)
SETTINGS max_insert_threads = 1, min_insert_block_size_rows = 3000000, min_insert_block_size_bytes = 1000000000;
ALTER TABLE t_group_by_order_skip ADD PROJECTION p_y (SELECT * ORDER BY y);
INSERT INTO t_group_by_order_skip SELECT number, number % 200000, 1 FROM numbers(3000000)
SETTINGS max_insert_threads = 1, min_insert_block_size_rows = 3000000, min_insert_block_size_bytes = 1000000000;

-- The projection ties with the base. Pruning the uncovered part removes the UnionStep.
SELECT countIf(explain LIKE '%ReadFromMergeTree (p_y)%')
FROM (EXPLAIN SELECT y, sum(k) FROM t_group_by_order_skip WHERE f = 1 GROUP BY y
      SETTINGS use_skip_indexes = 1, use_skip_indexes_on_data_read = 1, optimize_projection_skip_index_ratio = 0.5);
SELECT countIf(explain LIKE '%AggregatingInOrderTransform%')
FROM (EXPLAIN PIPELINE SELECT y, sum(k) FROM t_group_by_order_skip WHERE f = 1 GROUP BY y
      SETTINGS use_skip_indexes = 1, use_skip_indexes_on_data_read = 1, optimize_projection_skip_index_ratio = 0.5);
DROP TABLE t_group_by_order_skip;

CREATE TABLE t_group_by_order_whatif
(
    k UInt64,
    y UInt64,
    f UInt8,
    INDEX idx_f f TYPE minmax GRANULARITY 1
)
ENGINE = MergeTree ORDER BY k
SETTINGS index_granularity = 20, index_granularity_bytes = 0, min_bytes_for_wide_part = 0, add_minmax_index_for_numeric_columns = 0, auto_statistics_types = '';

INSERT INTO t_group_by_order_whatif SELECT number % 10, (number * 7919) % 2000, number % 10 < 3 FROM numbers(2000);
CREATE HYPOTHETICAL PROJECTION p_y ON t_group_by_order_whatif (SELECT * ORDER BY y);

-- Compare against the 30 marks left by the skip index. Losing the order of the small grouping key still saves read work.
SELECT replaceRegexpAll(trim(explain), '\\s+', ' ')
FROM (EXPLAIN WHATIF SELECT k, sum(y) FROM t_group_by_order_whatif WHERE y < 400 AND f = 1 GROUP BY k
      SETTINGS use_skip_indexes = 1, use_skip_indexes_on_data_read = 1, optimize_projection_skip_index_ratio = 0.1)
WHERE match(explain, '^ +(verdict|reason):');
DROP TABLE t_group_by_order_whatif;
