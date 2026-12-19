CREATE DATABASE IF NOT EXISTS b;
DROP TABLE IF EXISTS b.hits;
CREATE TABLE b.hits ENGINE = MergeTree ORDER BY (CounterID, EventDate, UserID, EventTime, WatchID)
SETTINGS index_granularity = 8192
AS SELECT * EXCEPT (EventTime, EventDate, ClientEventTime, LocalEventTime),
  toDateTime(assumeNotNull(EventTime)) AS EventTime, toDate(assumeNotNull(EventDate)) AS EventDate,
  toDateTime(assumeNotNull(ClientEventTime)) AS ClientEventTime, toDateTime(assumeNotNull(LocalEventTime)) AS LocalEventTime
FROM file('data/hits_*.parquet') SETTINGS schema_inference_make_columns_nullable = 0;
OPTIMIZE TABLE b.hits FINAL;
SELECT count(), uniqExact(_part) FROM b.hits;
