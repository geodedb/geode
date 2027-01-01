#!/usr/bin/env bash
# Ordering, counting, creation, query features, errors and literals.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=scripts/lib/throwaway_server.sh
source scripts/lib/throwaway_server.sh
# shellcheck source=tests/lib/rows.sh
source tests/lib/rows.sh

make build >/dev/null
start_throwaway_server

gq "CREATE (a:Person {id: 1, name: 'c', age: 30})-[:KNOWS]->(b:Person {id: 2, name: 'a', age: 20}),
    (:Person {id: 3, name: 'b', age: 40})" >/dev/null 2>&1

echo "== Ordering"
check_rows "ORDER BY id" "MATCH (n) RETURN n.id AS id ORDER BY n.id" '[{"id":1},{"id":2},{"id":3}]'
check_rows "ORDER BY name" "MATCH (n) RETURN n.name AS name ORDER BY n.name" '[{"name":"a"},{"name":"b"},{"name":"c"}]'
check_rows "ORDER BY age DESC" "MATCH (n) RETURN n.id AS id ORDER BY n.age DESC" '[{"id":3},{"id":1},{"id":2}]'
check_rows "ORDER BY with LIMIT" "MATCH (n) RETURN n.id AS id ORDER BY n.id LIMIT 2" '[{"id":1},{"id":2}]'

echo "== Counting"
check_rows "count nodes" "MATCH (n) RETURN count(n) AS total" '[{"total":3}]'
check_rows "count by label" "MATCH (n:Person) RETURN count(n) AS total" '[{"total":3}]'
check_rows "count edges" "MATCH (a)-[r]->(b) RETURN count(r) AS total" '[{"total":1}]'
check_rows "count with WHERE" "MATCH (n) WHERE n.id > 1 RETURN count(n) AS total" '[{"total":2}]'
check_status "a column beside count needs GROUP BY" "MATCH (n) RETURN n.id, count(n)" 42803

echo "== Creation"
check_write "several nodes" "CREATE (a:A), (b:B), (c:C)" "MATCH (n) RETURN count(n) AS total" '[{"total":6}]'
check_write "a node with a string" "CREATE (n:T {title: 'Test'})" \
    "MATCH (n:T) RETURN n.title AS title" '[{"title":"Test"}]'

echo "== Query features"
check_rows "property pattern" "MATCH (n {id: 1}) RETURN n.name AS name" '[{"name":"c"}]'
check_rows "path pattern" "MATCH (a)-[r]->(b) RETURN a.id AS source, b.id AS target" '[{"source":1,"target":2}]'
check_rows "expression" "MATCH (n:Person) RETURN n.id + 1 AS following ORDER BY n.id" '[{"following":2},{"following":3},{"following":4}]'
check_rows "WHERE" "MATCH (n) WHERE n.id < 2 RETURN n.id AS id" '[{"id":1}]'
check_row_count "OFFSET without ORDER BY" "MATCH (n:Person) RETURN n.id AS id OFFSET 1" 2
check_rows "DISTINCT" "MATCH (n:Person) RETURN DISTINCT n.name AS name ORDER BY n.name" \
    '[{"name":"a"},{"name":"b"},{"name":"c"}]'
check_rows "two patterns" "MATCH (a:Person), (b:Person) RETURN count(*) AS total" '[{"total":9}]'
check_rows "OPTIONAL MATCH" \
    "MATCH (n:Person) OPTIONAL MATCH (n)-[]->(m) RETURN count(n) AS sources, count(m) AS targets" \
    '[{"sources":3,"targets":1}]'

echo "== Errors"
check_status "invalid syntax" "MATCH (n RETURN n" 42000
check_status "unknown function" "MATCH (n) RETURN unknown_func(n)" 42002

echo "== Literals"
check_rows "literals" "RETURN 42 AS i, 'hello' AS s, \"test\" AS d, true AS t, false AS f, null AS z" \
    '[{"i":42,"s":"hello","d":"test","t":true,"f":false,"z":null}]'

report_checks
