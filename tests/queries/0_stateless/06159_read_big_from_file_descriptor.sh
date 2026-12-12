#!/usr/bin/env bash

CUR_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../shell_config.sh
. "$CUR_DIR"/../shell_config.sh

# `ReadBufferFromFileDescriptor::readBig` reads requests of at least 64 KiB directly into the destination, bypassing the buffer.
# `Native` reads its columns with `readBig`; the result must not depend on the read method and the size of the buffer.

FILE="${CLICKHOUSE_TMP}/${CLICKHOUSE_TEST_UNIQUE_NAME}.native"

${CLICKHOUSE_LOCAL} --query "
    INSERT INTO FUNCTION file('${FILE}', Native)
    SELECT number AS a, toString(number * 7919) AS s, toDecimal64(number, 3) AS d, toFixedString(toString(number % 1000), 4) AS f
    FROM numbers(300000) SETTINGS max_block_size = 100000"

for method in pread read mmap; do
    for buffer in 4096 65536 1048576; do
        ${CLICKHOUSE_LOCAL} --query "SELECT count(), sum(a), sum(cityHash64(s, d, f)) FROM file('${FILE}', Native)
            SETTINGS storage_file_read_method = '${method}', max_read_buffer_size = ${buffer}"
    done
done | uniq -c | sed 's/^ *//'

rm -f "${FILE}"
