#!/usr/bin/env bash

CUR_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shell_config.sh
. "$CUR_DIR"/../shell_config.sh

# With `storage_file_read_method` `read` or `pread`, parallel parsing reads the file directly into the segments for the formats
# that allow it (`ParallelParsingInputFormat::ReadBufferIntoSegment`), and copies only the data read past the end of a segment
# to the next one. The data and the row numbers must not depend on it, wherever the reads and the segment ends fall.
# `JSONEachRow` does not allow it (its segmentation engine skips whitespace without saving it) and must not be affected.

PREFIX="${CLICKHOUSE_TMP}/${CLICKHOUSE_TEST_UNIQUE_NAME}"

STRINGS="SELECT concat(repeat('a', number % 150), ['', '\\\\', '\"', '\r', ';', '\t', '\n', ','][1 + number % 8], repeat('b', number % 67), 'z') AS s, toString(number) AS n FROM numbers(3000)"

${CLICKHOUSE_LOCAL} --query "
    INSERT INTO FUNCTION file('${PREFIX}.txt', TSVRaw, 's String') SELECT replaceAll(replaceAll(s, '\n', ''), '\t', '') FROM (${STRINGS});
    INSERT INTO FUNCTION file('${PREFIX}.tsv', TSV, 's String, n String') ${STRINGS};
    INSERT INTO FUNCTION file('${PREFIX}.csv', CSV, 's String, n String') ${STRINGS};
    INSERT INTO FUNCTION file('${PREFIX}.json', TSVRaw, 's String') SELECT concat(toJSONString(map('s', s, 'n', n)), repeat(' ', toUInt64(n) % 3)) FROM (${STRINGS});
"

function check()
{
    local file=$1 format=$2 structure=$3 extra=$4
    local query="SELECT count(), sum(cityHash64(*, _row_number)) FROM file('${PREFIX}.${file}', ${format}, '${structure}')"
    local reference
    reference=$(${CLICKHOUSE_LOCAL} --query "${query} SETTINGS input_format_parallel_parsing = 0 ${extra}" 2>&1)
    for method in pread read mmap; do
        for chunk_and_block in "1 1" "1000 7" "65536 65409" "1048576 1000"; do
            read -r chunk block <<< "${chunk_and_block}"
            local result
            result=$(${CLICKHOUSE_LOCAL} --query "${query} SETTINGS input_format_parallel_parsing = 1, max_threads = 4,
                storage_file_read_method = '${method}', min_chunk_bytes_for_parallel_parsing = ${chunk}, max_block_size = ${block} ${extra}" 2>&1)
            [ "${result}" == "${reference}" ] || echo "${format} ${file} ${method} chunk=${chunk} block=${block}: ${result} != ${reference}"
        done
    done
    echo "${format} ${file}: $(echo "${reference}" | cut -f1) rows"
}

check txt LineAsString 'line String' ''
check txt Regexp 's String' ", format_regexp = '(.*)', format_regexp_escaping_rule = 'Raw'"
check txt TSVRaw 's String' ''
check tsv TSV 's String, n String' ''
check csv CSV 's String, n String' ''
check json JSONEachRow 's String, n String' ''

rm -f "${PREFIX}".*
