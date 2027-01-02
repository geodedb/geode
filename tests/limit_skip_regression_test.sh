#!/usr/bin/env bash
# LIMIT and OFFSET/SKIP. ISO GQL does not require ORDER BY for either
# (docs/BINARY_PROTOCOL.md: unordered pagination succeeds with 00000).
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=scripts/lib/throwaway_server.sh
source scripts/lib/throwaway_server.sh
# shellcheck source=tests/lib/rows.sh
source tests/lib/rows.sh

make build >/dev/null
start_throwaway_server
gq "CREATE (a:P {id: 1, name: 'c', age: 30}), (b:P {id: 2, name: 'a', age: 20}),
    (c:P {id: 3, name: 'b', age: 40})" >/dev/null 2>&1

check_row_count "LIMIT without ORDER BY" "MATCH (n:P) RETURN n.id AS id LIMIT 2" 2
check_row_count "LIMIT with WHERE" "MATCH (n:P) WHERE n.id > 1 RETURN n.id AS id LIMIT 10" 2
check_row_count "LIMIT 0" "MATCH (n:P) RETURN n.id AS id LIMIT 0" 0
check_row_count "large LIMIT" "MATCH (n:P) RETURN n.id AS id LIMIT 1000000" 3
check_row_count "SKIP without ORDER BY" "MATCH (n:P) RETURN n.id AS id SKIP 1" 2
check_row_count "OFFSET without ORDER BY" "MATCH (n:P) RETURN n.id AS id OFFSET 2" 1
check_row_count "OFFSET and LIMIT without ORDER BY" "MATCH (n:P) RETURN n.id AS id OFFSET 1 LIMIT 1" 1
check_row_count "SKIP 0" "MATCH (n:P) RETURN n.id AS id SKIP 0" 3
check_rows "ORDER BY then SKIP" "MATCH (n:P) RETURN n.id AS id ORDER BY n.id SKIP 1" '[{"id":2},{"id":3}]'
check_rows "ORDER BY, OFFSET and LIMIT" "MATCH (n:P) RETURN n.id AS id ORDER BY n.age DESC OFFSET 1 LIMIT 1" '[{"id":1}]'
check_rows "ORDER BY, SKIP and LIMIT" "MATCH (n:P) RETURN n.id AS id ORDER BY n.name SKIP 1 LIMIT 1" '[{"id":3}]'
check_rows "count with LIMIT" "MATCH (n:P) RETURN count(n) AS total LIMIT 1" '[{"total":3}]'

report_checks
