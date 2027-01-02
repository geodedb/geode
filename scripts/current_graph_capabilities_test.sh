#!/usr/bin/env bash
# Graph capabilities of the built server: each feature is run against a
# throwaway server and checked by the value it returns.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=scripts/lib/throwaway_server.sh
source scripts/lib/throwaway_server.sh
# shellcheck source=tests/lib/rows.sh
source tests/lib/rows.sh

make build >/dev/null
start_throwaway_server

# write <name> <statement> <count query returning `total`> <expected total>
write() {
    check_status "$1" "$2" 00000
    check_rows "$1: result" "$3" "[{\"total\":$4}]"
}

echo "== Expressions"
check_rows "integer" "RETURN 1 AS num" '[{"num":1}]'
check_rows "string" "RETURN 'hello' AS greeting" '[{"greeting":"hello"}]'
check_rows "arithmetic" "RETURN 2 + 3 AS total" '[{"total":5}]'
check_rows "boolean" "RETURN true AS flag" '[{"flag":true}]'

echo "== Creation"
nodes="MATCH (n) RETURN count(n) AS total"
write "vertex" "CREATE (n)" "$nodes" 1
write "vertex with label" "CREATE (p:Person)" "$nodes" 2
write "vertex with properties" "CREATE (p:Person {name: 'Alice', age: 30})" "$nodes" 3
write "edge" "CREATE (a:Person)-[:KNOWS]->(b:Person)" \
    "MATCH (a)-[r:KNOWS]->(b) RETURN count(r) AS total" 1

echo "== Matching"
check_rows "label" "MATCH (p:Person) RETURN count(p) AS total" '[{"total":4}]'
check_rows "property filter" "MATCH (p:Person) WHERE p.age > 25 RETURN p.name AS name" '[{"name":"Alice"}]'
check_rows "variable length path" "MATCH (a)-[*1..3]->(b) RETURN count(*) AS total" '[{"total":1}]'
check_rows "OPTIONAL MATCH" \
    "MATCH (a) OPTIONAL MATCH (a)-[r]->(b) RETURN count(a) AS sources, count(b) AS targets" \
    '[{"sources":5,"targets":1}]'
gq "CREATE (:Company {name: 'Acme'})" >/dev/null 2>&1
union="MATCH (a:Person) WHERE a.name = 'Alice' RETURN a.name AS name
    UNION MATCH (b:Company) RETURN b.name AS name"
out=$(gq "$union" 2>/dev/null) || true
ok=no
[[ "$out" == *'{"name":"Alice"}'* && "$out" == *'{"name":"Acme"}'* &&
    $(grep -o '{"name":"[A-Za-z]*"}' <<<"$out" | wc -l) -eq 2 ]] && ok=yes
result "UNION" "$ok" "$out"

echo "== Modification"
check_status "SET" "MATCH (p:Person) WHERE p.name = 'Alice' SET p.age = 31" 00000
check_rows "SET: result" "MATCH (p:Person) WHERE p.name = 'Alice' RETURN p.age AS age" '[{"age":31}]'
# 13.5 GR 5: a node that still has edges is not deleted (G1001).
check_status "DELETE of a connected node is refused" "MATCH (n) DELETE n" G1001
check_rows "refused DELETE removes nothing" "$nodes" '[{"total":6}]'
write "DETACH DELETE" "MATCH (n) DETACH DELETE n" "$nodes" 0

echo "== Schema"
check_status "CREATE CONSTRAINT" \
    "CREATE CONSTRAINT user_email_unique FOR (n:User) REQUIRE n.email IS UNIQUE" 00000
gq "CREATE (:User {email: 'a@example.com', name: 'A'})" >/dev/null 2>&1
check_status "constraint refuses a duplicate" "CREATE (:User {email: 'a@example.com'})" 23505
check_status "CREATE INDEX" "CREATE INDEX user_name_idx FOR (n:User) ON (n.name)" 00000
out=$(gq "SHOW INDEXES" 2>/dev/null) || true
ok=no
[[ "$out" == *'"name":"user_name_idx"'* ]] && ok=yes
result "SHOW INDEXES lists the index" "$ok" "$out"

report_checks
