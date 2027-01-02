#!/usr/bin/env bash
# CREATE INDEX, SHOW INDEXES and DROP INDEX, checked by what they return.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=scripts/lib/throwaway_server.sh
source scripts/lib/throwaway_server.sh
# shellcheck source=tests/lib/rows.sh
source tests/lib/rows.sh

make build >/dev/null
start_throwaway_server

# index_listed <name> <index> <yes|no>
index_listed() {
    local out ok=no found=no
    out=$(gq "SHOW INDEXES" 2>/dev/null) || true
    [[ "$out" == *"\"name\":\"$2\""* ]] && found=yes
    [[ "$out" == *'"status_class":"00000"'* && "$found" == "$3" ]] && ok=yes
    result "$1" "$ok" "$out"
}

gq "CREATE (:Person {name: 'Alice', age: 30}), (:Person {name: 'Bob', age: 25}),
    (:Person {name: 'Charlie', age: 35})" >/dev/null 2>&1

check_status "CREATE INDEX" "CREATE INDEX person_name_idx FOR (n:Person) ON (n.name)" 00000
index_listed "the index is listed" person_name_idx yes
check_status "CREATE INDEX IF NOT EXISTS again" \
    "CREATE INDEX IF NOT EXISTS person_name_idx FOR (n:Person) ON (n.name)" 00000
check_status "CREATE INDEX on two properties" \
    "CREATE INDEX person_full_idx FOR (n:Person) ON (n.name, n.age)" 00000
index_listed "the two-property index is listed" person_full_idx yes
check_rows "equality on an indexed property" \
    "MATCH (n:Person {name: 'Alice'}) RETURN n.age AS age" '[{"age":30}]'
check_rows "range on an indexed property" \
    "MATCH (n:Person) WHERE n.name > 'Alice' RETURN n.name AS name ORDER BY n.name" \
    '[{"name":"Bob"},{"name":"Charlie"}]'
check_status "DROP INDEX" "DROP INDEX person_name_idx" 00000
index_listed "the dropped index is gone" person_name_idx no
check_rows "the data is still there" "MATCH (n:Person) RETURN count(n) AS total" '[{"total":3}]'
check_status "DROP INDEX IF EXISTS of no index" "DROP INDEX IF EXISTS no_such_idx" 00000

report_checks
