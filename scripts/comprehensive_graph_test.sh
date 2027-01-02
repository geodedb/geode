#!/usr/bin/env bash
# Graph database features: creation, matching, modification, types, errors.
# Every check compares the returned values, or the GQLSTATE of a statement that
# must be refused, against a throwaway server. Expectations follow ISO/IEC
# 39075 and the documentation: treat a failure as a defect.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
# shellcheck source=scripts/lib/throwaway_server.sh
source scripts/lib/throwaway_server.sh
# shellcheck source=tests/lib/rows.sh
source tests/lib/rows.sh

make build >/dev/null
start_throwaway_server

nodes="MATCH (n) RETURN count(n) AS total"
edges="MATCH ()-[r]->() RETURN count(r) AS total"
knows="MATCH ()-[r:KNOWS]->() RETURN count(r) AS total"

echo "== Node creation"
check_write "anonymous node" "CREATE (n)" "$nodes" '[{"total":1}]'
check_write "labeled node" "CREATE (p:Person)" "MATCH (p:Person) RETURN count(p) AS total" '[{"total":1}]'
check_write "multiple labels" "CREATE (p:Person:Employee)" "MATCH (p:Employee) RETURN count(p) AS total" '[{"total":1}]'
check_write "integer properties" "CREATE (p {age: 30, score: 95})" \
    "MATCH (p) WHERE p.score = 95 RETURN p.age AS age" '[{"age":30}]'
check_write "boolean properties" "CREATE (p {active: true, verified: false})" \
    "MATCH (p) WHERE p.verified = false RETURN p.active AS active" '[{"active":true}]'
check_write "string properties" "CREATE (p {name: 'Alice'})" \
    "MATCH (p) WHERE p.name = 'Alice' RETURN p.name AS name" '[{"name":"Alice"}]'
check_write "mixed properties" "CREATE (p:Person {name: 'Alice', age: 30, active: true})" \
    "MATCH (p:Person) WHERE p.name = 'Alice' RETURN p.name AS name, p.age AS age, p.active AS active" \
    '[{"name":"Alice","age":30,"active":true}]'

echo "== Node queries"
check_rows "count all nodes" "$nodes" '[{"total":7}]'
check_rows "find by label" "MATCH (p:Person) RETURN count(p) AS total" '[{"total":3}]'
check_rows "property comparison" "MATCH (p) WHERE p.age > 25 RETURN count(p) AS older" '[{"older":2}]'
check_row_set "return node properties" \
    "MATCH (p) WHERE p.age IS NOT NULL RETURN p.age AS age, p.active AS active" \
    '{"age":30,"active":null}' '{"age":30,"active":true}'

echo "== Edge creation"
check_write "simple edge" "CREATE (a)-[:KNOWS]->(b)" "$edges" '[{"total":1}]'
check_write "edge with properties" "CREATE (a)-[:KNOWS {since: 2020}]->(b)" \
    "MATCH ()-[r]->() WHERE r.since IS NOT NULL RETURN r.since AS since" '[{"since":2020}]'
check_write "labeled nodes with edge" "CREATE (a:Person)-[:KNOWS]->(b:Person)" \
    "MATCH (a:Person)-[r:KNOWS]->(b:Person) RETURN count(r) AS total" '[{"total":1}]'
check_write "complex pattern" \
    "CREATE (a:Person {age: 25})-[:WORKS_AT {since: 2020}]->(c:Company {name: 'TechCorp'})" \
    "MATCH (a:Person)-[r:WORKS_AT]->(c:Company) RETURN a.age AS age, r.since AS since, c.name AS company" \
    '[{"age":25,"since":2020,"company":"TechCorp"}]'

echo "== Edge queries"
check_rows "count relationships" "$edges" '[{"total":4}]'
check_rows "find by relationship type" "$knows" '[{"total":3}]'
check_row_set "relationship properties" \
    "MATCH ()-[r]->() WHERE r.since IS NOT NULL RETURN r.since AS since" \
    '{"since":2020}' '{"since":2020}'
check_rows "path traversal" \
    "MATCH (a)-[r:KNOWS]->(b) RETURN count(a) AS sources, count(b) AS targets" \
    '[{"sources":3,"targets":3}]'

echo "== Modification"
check_write "SET property" "MATCH (p) SET p.updated = true" \
    "MATCH (p) WHERE p.updated = true RETURN count(p) AS total" '[{"total":15}]'
check_write "update property" "MATCH (p) WHERE p.age = 30 SET p.age = 31" \
    "MATCH (p) WHERE p.age = 31 RETURN count(p) AS total" '[{"total":2}]'
check_write "DELETE relationship" "MATCH (a)-[r:KNOWS]->(b) DELETE r" "$knows" '[{"total":0}]'
check_status "DELETE of a connected node" "MATCH (n) WHERE n.age = 25 DELETE n" G1001
check_rows "refused DELETE removes nothing" "$nodes" '[{"total":15}]'
check_write "DETACH DELETE" "MATCH (n) DETACH DELETE n" "$nodes" '[{"total":0}]'

echo "== Advanced queries"
check_write "data for the advanced queries" \
    "CREATE (:Person {age: 30, active: true})-[:KNOWS]->(:Company {employees: 5})" \
    "$edges" '[{"total":1}]'
check_rows "variable length paths" "MATCH (a)-[]->{1,3}(b) RETURN count(*) AS path_count" '[{"path_count":1}]'
check_row_set "OPTIONAL MATCH" \
    "MATCH (a) OPTIONAL MATCH (a)-[r]->(b) RETURN a.age AS source, b.employees AS target" \
    '{"source":30,"target":5}' '{"source":null,"target":null}'
check_row_set "UNION" \
    "MATCH (a:Person) RETURN a.age AS age UNION MATCH (c:Company) RETURN c.employees AS age" \
    '{"age":30}' '{"age":5}'
check_rows "EXISTS subquery" \
    "MATCH (p:Person) WHERE EXISTS { MATCH (p)-[:KNOWS]->() } RETURN p.age AS age" '[{"age":30}]'

echo "== Aggregation"
check_rows "count" "MATCH (p:Person) RETURN count(p) AS total" '[{"total":1}]'
check_rows "sum" "MATCH (p) WHERE p.age IS NOT NULL RETURN sum(p.age) AS total_age" '[{"total_age":30}]'
check_rows "avg" "MATCH (p) WHERE p.age IS NOT NULL RETURN avg(p.age) AS avg_age" '[{"avg_age":30}]'
check_rows "min and max" "MATCH (p) RETURN min(p.age) AS min_age, max(p.age) AS max_age" \
    '[{"min_age":30,"max_age":30}]'
check_row_set "GROUP BY" "MATCH (p) RETURN p.active AS active, count(p) AS node_count GROUP BY active" \
    '{"active":true,"node_count":1}' '{"active":null,"node_count":1}'

echo "== Data types"
check_write "null value" "CREATE (p:Nulls {value: null})" \
    "MATCH (p:Nulls) RETURN p.value AS value" '[{"value":null}]'
check_write "negative numbers" "CREATE (p:Negative {debt: -1000, score: -5.5})" \
    "MATCH (p:Negative) RETURN p.debt AS debt, p.score AS score" '[{"debt":-1000,"score":"-5.5"}]'
check_write "large integer" "CREATE (p:Large {big: 9223372036854775807})" \
    "MATCH (p:Large) RETURN p.big AS large" '[{"large":9223372036854775807}]'
check_write "decimal numbers" "CREATE (p:Decimals {pi: 3.14159, e: 2.718})" \
    "MATCH (p:Decimals) RETURN p.pi AS pi, p.e AS e" '[{"pi":"3.14159","e":"2.718"}]'
check_write "list" "CREATE (p:Tagged {tags: ['tag1', 'tag2', 'tag3']})" \
    "MATCH (p:Tagged) RETURN p.tags AS tags" '[{"tags":["tag1","tag2","tag3"]}]'

echo "== Errors"
check_status "invalid syntax" "INVALID QUERY SYNTAX" 42000
check_rows "missing property is null" "MATCH (p:Person) RETURN p.nonexistent AS prop" '[{"prop":null}]'
check_rows "type mismatch matches nothing" "MATCH (p) WHERE p.age = 'not_a_number' RETURN p.age AS age" '[]'
check_status "division by zero" "RETURN 1 / 0 AS result" 22012

echo "== Transactions"
check_batch "COMMIT keeps the write" "START TRANSACTION
CREATE (:Txn)
COMMIT
MATCH (t:Txn) RETURN count(t) AS kept" '[{"kept":1}]'
check_batch "ROLLBACK discards the write" "START TRANSACTION
CREATE (:Undone)
ROLLBACK
MATCH (t:Undone) RETURN count(t) AS undone" '[{"undone":0}]'

report_checks
