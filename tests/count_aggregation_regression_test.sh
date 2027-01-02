#!/usr/bin/env bash
# Aggregate values. Aliases are given because the default column name of
# count(n) differs with and without WHERE.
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

check_rows "count" "MATCH (n) RETURN count(n) AS total" '[{"total":3}]'
check_rows "count by label" "MATCH (n:P) RETURN count(n) AS total" '[{"total":3}]'
check_rows "count with WHERE" "MATCH (n) WHERE n.id > 1 RETURN count(n) AS total" '[{"total":2}]'
check_rows "count of no match" "MATCH (n:NonexistentLabel) RETURN count(n) AS total" '[{"total":0}]'
check_rows "sum" "MATCH (n:P) RETURN sum(n.id) AS total" '[{"total":6}]'
mixed=$(gq "MATCH (n:P) RETURN n, count(n)" 2>/dev/null) || true
ok=no
[[ "$mixed" == *'"status_class":"42803"'* ]] && ok=yes
result "a column beside an aggregate needs GROUP BY" "$ok" "$mixed"

report_checks
