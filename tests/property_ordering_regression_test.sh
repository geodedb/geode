#!/usr/bin/env bash
# ORDER BY a property: the rows come back in that property's order.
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
gq "MATCH (a:P {id: 1}), (b:P {id: 2}) CREATE (a)-[:K {since: 2021}]->(b)" >/dev/null 2>&1
gq "MATCH (a:P {id: 2}), (b:P {id: 3}) CREATE (a)-[:K {since: 2019}]->(b)" >/dev/null 2>&1

check_rows "by id" "MATCH (n:P) RETURN n.id AS id ORDER BY n.id" '[{"id":1},{"id":2},{"id":3}]'
check_rows "by id descending" "MATCH (n:P) RETURN n.id AS id ORDER BY n.id DESC" '[{"id":3},{"id":2},{"id":1}]'
check_rows "by number" "MATCH (n:P) RETURN n.id AS id ORDER BY n.age" '[{"id":2},{"id":1},{"id":3}]'
check_rows "by string" "MATCH (n:P) RETURN n.id AS id ORDER BY n.name" '[{"id":2},{"id":3},{"id":1}]'
check_rows "by two properties" "MATCH (n:P) RETURN n.id AS id ORDER BY n.name, n.age" '[{"id":2},{"id":3},{"id":1}]'
check_rows "with WHERE" "MATCH (n:P) WHERE n.id > 1 RETURN n.id AS id ORDER BY n.id" '[{"id":2},{"id":3}]'
check_rows "with LIMIT" "MATCH (n:P) RETURN n.id AS id ORDER BY n.id LIMIT 2" '[{"id":1},{"id":2}]'
check_rows "by edge property" "MATCH (a:P)-[r:K]->(b:P) RETURN a.id AS id ORDER BY r.since" '[{"id":2},{"id":1}]'

report_checks
