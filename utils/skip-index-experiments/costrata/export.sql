-- Export the benchmarked columns in physical (granule) order. Run with: clickhouse local --path chdata --queries-file export.sql
-- For the time-ordered layout replace `ORDER BY _part_offset` with `ORDER BY EventTime, _part_offset` and the file name with hits_cols_time.parquet.
SELECT CounterID, toUInt16(EventDate) AS EventDate, UserID, toUInt32(EventTime) AS EventTime, WatchID,
 RegionID, ClientIP, URLHash, RefererHash, cityHash64(SearchPhrase) AS SearchPhraseHash, SearchPhrase != '' AS HasSearchPhrase,
 cityHash64(MobilePhoneModel) AS MobilePhoneModelHash, cityHash64(Title) AS TitleHash,
 ResolutionWidth, ResolutionHeight, WindowClientWidth, WindowClientHeight, AdvEngineID, SearchEngineID, TraficSourceID,
 IsRefresh, DontCountHits, IsLink, IsDownload, IsMobile, OS, UserAgent, Age, Sex, Income,
 SendTiming, DNSTiming, ConnectTiming, ResponseStartTiming, ResponseEndTiming, FetchTiming, HTTPError,
 toUInt32(ClientEventTime) AS ClientEventTime, ParamPrice, CodeVersion, IPNetworkID, URLRegionID, RefererRegionID
FROM b.hits ORDER BY _part_offset INTO OUTFILE 'hits_cols.parquet' TRUNCATE FORMAT Parquet;
