-- A one-byte needle of `position`, `positionUTF8`, `locate`, `countSubstrings` and `countSubstringsCaseInsensitive` is searched
-- for with a bit mask over all strings at once. Compare with other ways to compute the same, for strings shorter and longer than
-- the 64-byte blocks, with no, one and many matches, and with multi-byte UTF-8 characters before the match.

SELECT
    countIf(position(s, ';') != if(length(splitByChar(';', s)) > 1, length(splitByChar(';', s)[1]) + 1, 0)),
    countIf(position(s, ';') != positionCaseInsensitive(s, ';')),
    countIf(locate(';', s) != positionCaseInsensitive(s, ';')),
    countIf(positionUTF8(s, ';') != positionCaseInsensitiveUTF8(s, ';')),
    countIf(positionUTF8(s, 'a') != if(position(s, 'a') = 0, 0, lengthUTF8(substring(s, 1, position(s, 'a') - 1)) + 1)),
    countIf(countSubstrings(s, 'a') != length(s) - length(replaceAll(s, 'a', ''))),
    countIf(countSubstringsCaseInsensitive(s, 'A') != length(s) - length(replaceAll(replaceAll(s, 'a', ''), 'A', ''))),
    count()
FROM
(
    SELECT concat(repeat('ä', number % 3), arrayStringConcat(arrayMap(x -> ['a', ';', 'ä', 'A', 'xyz', ''][1 + cityHash64(number, x) % 6], range(number % 150)))) AS s
    FROM numbers(20000)
);

SELECT position(s, ';'), positionUTF8(s, ';'), countSubstrings(s, ';'), countSubstringsCaseInsensitive(s, 'X')
FROM (SELECT arrayJoin(['', ';', 'a;', ';;', 'ää;', 'abc', concat(repeat('x', 70), ';'), repeat(';', 130), 'äöü;x;X']) AS s);
