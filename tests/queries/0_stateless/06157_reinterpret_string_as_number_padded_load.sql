-- `reinterpretAs` from `String` to a number of up to 8 bytes loads 8 bytes at once and masks off the bytes past the end of the
-- string. Compare with explicit zero padding, for strings shorter and longer than the result.

SELECT
    countIf(reinterpretAsUInt64(s) != reinterpretAsUInt64(substring(concat(s, repeat('\0', 8)), 1, 8))),
    countIf(reinterpretAsUInt32(s) != reinterpretAsUInt32(substring(concat(s, repeat('\0', 4)), 1, 4))),
    countIf(reinterpretAsUInt16(s) != reinterpretAsUInt16(substring(concat(s, '\0\0'), 1, 2))),
    countIf(reinterpretAsInt8(s) != reinterpretAsInt8(substring(concat(s, '\0'), 1, 1))),
    countIf(reinterpretAsFloat64(s) != reinterpretAsFloat64(substring(concat(s, repeat('\0', 8)), 1, 8)) AND NOT isNaN(reinterpretAsFloat64(s))),
    count()
FROM (SELECT substring('abcdefghij\xFF\x80', 1 + number % 3, number % 13) AS s FROM numbers(1000));

SELECT reinterpretAsUInt64(''), reinterpretAsUInt64('a'), reinterpretAsUInt64('abcdefgh'), reinterpretAsUInt64('abcdefghi'), reinterpretAsUInt16('ab'), reinterpretAsUInt32('abc'), reinterpretAsInt64('\xFF');
