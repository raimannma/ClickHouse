SET enable_parallel_replicas = 0, automatic_parallel_replicas_mode = 0;
SET optimize_use_projections = 1, optimize_use_implicit_projections = 0;
SET force_optimize_projection = 0, prefer_optimize_projection = 0;
SET use_query_condition_cache = 0, use_skip_indexes = 0;

CREATE TABLE t_grouping_cost
(
    k UInt64,
    y UInt64,
    id UInt64,
    v UInt64,
    PROJECTION p_y (SELECT * ORDER BY y),
    PROJECTION p_id (SELECT * ORDER BY id)
)
ENGINE = MergeTree ORDER BY k
SETTINGS index_granularity = 1024, index_granularity_bytes = 0, min_bytes_for_wide_part = 0, add_minmax_index_for_numeric_columns = 0, auto_statistics_types = '';

INSERT INTO t_grouping_cost SELECT intHash64(number) % 200000, number % 200000, number, number % 1000 FROM numbers(3000000)
SETTINGS max_insert_threads = 1, min_insert_block_size_rows = 3000000, min_insert_block_size_bytes = 1000000000;

-- A nearly unique key yields little reuse within each ordered group.
SELECT countIf(explain LIKE '%ReadFromMergeTree (p_id)%')
FROM (EXPLAIN SELECT id, sum(v) FROM t_grouping_cost GROUP BY id
      SETTINGS optimize_aggregation_in_order = 1, preferred_optimize_projection_name = 'p_id');

-- The same number of input rows, with repeated keys and a larger hash table than L2.
SELECT countIf(explain LIKE '%ReadFromMergeTree (p_y)%')
FROM (EXPLAIN SELECT y, sum(v) FROM t_grouping_cost GROUP BY y
      SETTINGS optimize_aggregation_in_order = 1, preferred_optimize_projection_name = 'p_y');
SELECT countIf(explain LIKE '%AggregatingInOrderTransform%') > 0
FROM (EXPLAIN PIPELINE SELECT y, sum(v) FROM t_grouping_cost GROUP BY y
      SETTINGS optimize_aggregation_in_order = 1, preferred_optimize_projection_name = 'p_y');
SELECT countIf(explain LIKE '%ReadFromMergeTree (p_y)%')
FROM (EXPLAIN SELECT y, sum(v) FROM t_grouping_cost GROUP BY y
      SETTINGS optimize_aggregation_in_order = 0, preferred_optimize_projection_name = 'p_y');

-- A large reduction in the input read can pay for losing the base table's order.
SELECT countIf(explain LIKE '%ReadFromMergeTree (p_id)%')
FROM (EXPLAIN SELECT k, sum(v) FROM t_grouping_cost WHERE id < 1500000 GROUP BY k
      SETTINGS optimize_aggregation_in_order = 1, preferred_optimize_projection_name = 'p_id');

-- When pruning saves too little read work, reuse the base table's grouping order.
SELECT countIf(explain LIKE '%ReadFromMergeTree (p_id)%')
FROM (EXPLAIN SELECT k, sum(v) FROM t_grouping_cost WHERE id < 2700000 GROUP BY k
      SETTINGS optimize_aggregation_in_order = 1, preferred_optimize_projection_name = 'p_id');

DROP TABLE t_grouping_cost;
