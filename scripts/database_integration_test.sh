#!/usr/bin/env bash
# Database basics: CRUD, aggregation, ordering, types, set operations, transactions.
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

echo "== Basic queries"
check_rows "return" "RETURN 1 AS num" '[{"num":1}]'
check_rows "arithmetic" "RETURN 2 + 3 AS total" '[{"total":5}]'
check_rows "booleans" "RETURN true AS bool_val, false AS bool_false" '[{"bool_val":true,"bool_false":false}]'
check_rows "multiple columns" "RETURN 1 AS a, 2 AS b, 3 AS c" '[{"a":1,"b":2,"c":3}]'

echo "== Creation"
check_write "single node" "CREATE (n:Person {name: 'Alice', age: 30})" "$nodes" '[{"total":1}]'
check_write "two nodes" "CREATE (n:Person {name: 'Bob', age: 25}), (m:Person {name: 'Charlie', age: 35})" \
    "$nodes" '[{"total":3}]'
check_write "relationship" \
    "MATCH (a:Person {name: 'Alice'}), (b:Person {name: 'Bob'}) CREATE (a)-[:KNOWS {since: 2020}]->(b)" \
    "MATCH (a)-[r:KNOWS]->(b) RETURN a.name AS source, r.since AS since, b.name AS target" \
    '[{"source":"Alice","since":2020,"target":"Bob"}]'
check_write "path with new nodes" \
    "CREATE (a:Person {name: 'David'})-[:WORKS_AT {role: 'Engineer'}]->(c:Company {name: 'TechCorp'})" \
    "MATCH (a)-[r:WORKS_AT]->(c) RETURN a.name AS person, r.role AS role, c.name AS company" \
    '[{"person":"David","role":"Engineer","company":"TechCorp"}]'

echo "== Retrieval"
check_rows "count all nodes" "$nodes" '[{"total":5}]'
check_rows "match label" "MATCH (p:Person) RETURN p.name AS name ORDER BY p.name" \
    '[{"name":"Alice"},{"name":"Bob"},{"name":"Charlie"},{"name":"David"}]'
check_rows "property filter" \
    "MATCH (p:Person) WHERE p.age > 25 RETURN p.name AS name, p.age AS age ORDER BY p.age" \
    '[{"name":"Alice","age":30},{"name":"Charlie","age":35}]'

echo "== Modification"
check_write "SET property" "MATCH (p:Person {name: 'Alice'}) SET p.city = 'New York'" \
    "MATCH (p:Person {name: 'Alice'}) RETURN p.city AS city" '[{"city":"New York"}]'
check_write "update property" "MATCH (p:Person {name: 'Bob'}) SET p.age = p.age + 1" \
    "MATCH (p:Person {name: 'Bob'}) RETURN p.age AS age" '[{"age":26}]'
check_write "REMOVE property" "MATCH (p:Person {name: 'Charlie'}) REMOVE p.age" \
    "MATCH (p:Person {name: 'Charlie'}) RETURN p.age AS age" '[{"age":null}]'

echo "== Aggregation"
check_rows "count" "MATCH (p:Person) RETURN count(p) AS person_count" '[{"person_count":4}]'
check_rows "avg" "MATCH (p:Person) WHERE p.age IS NOT NULL RETURN avg(p.age) AS avg_age" '[{"avg_age":28}]'
check_rows "min and max" \
    "MATCH (p:Person) WHERE p.age IS NOT NULL RETURN min(p.age) AS min_age, max(p.age) AS max_age" \
    '[{"min_age":26,"max_age":30}]'
check_rows "count beside a literal" "MATCH (p:Person) RETURN count(p) AS total, 'people' AS group_name" \
    '[{"total":4,"group_name":"people"}]'

echo "== Ordering and limiting"
aged="MATCH (p:Person) WHERE p.age IS NOT NULL RETURN p.name AS name ORDER BY p.age"
check_rows "ascending" "$aged ASC" '[{"name":"Bob"},{"name":"Alice"}]'
check_rows "descending" "$aged DESC" '[{"name":"Alice"},{"name":"Bob"}]'
check_rows "LIMIT" "MATCH (p:Person) RETURN p.name AS name ORDER BY p.name LIMIT 2" \
    '[{"name":"Alice"},{"name":"Bob"}]'
check_rows "SKIP and LIMIT" "MATCH (p:Person) RETURN p.name AS name ORDER BY p.name SKIP 1 LIMIT 2" \
    '[{"name":"Bob"},{"name":"Charlie"}]'

echo "== Data types"
check_rows "integers" "RETURN 42 AS small_value, 9223372036854775807 AS large_value" \
    '[{"small_value":42,"large_value":9223372036854775807}]'
check_rows "decimals" "RETURN 3.14159 AS pi, 2.718281828 AS e" '[{"pi":"3.14159","e":"2.718281828"}]'
check_rows "strings" "RETURN 'hello' AS str, 'unicode: 🌟' AS unicode_str" \
    '[{"str":"hello","unicode_str":"unicode: 🌟"}]'
check_rows "date" "RETURN date('2023-12-25') AS christmas" '[{"christmas":{"type":"DATE","value":"2023-12-25"}}]'
check_rows "list" "RETURN [1, 2, 3, 4, 5] AS numbers" '[{"numbers":[1,2,3,4,5]}]'

echo "== Set operations"
check_row_set "UNION" "RETURN 1 AS x UNION RETURN 2 AS x" '{"x":1}' '{"x":2}'
check_rows "UNION ALL" "RETURN 1 AS x UNION ALL RETURN 1 AS x" '[{"x":1},{"x":1}]'
check_rows "INTERSECT" "RETURN 1 AS x INTERSECT RETURN 1 AS x" '[{"x":1}]'
check_rows "EXCEPT" "RETURN 1 AS x EXCEPT RETURN 2 AS x" '[{"x":1}]'

echo "== Transactions"
check_batch "COMMIT keeps the write" "START TRANSACTION
CREATE (:TestNode {id: 999})
COMMIT
MATCH (n:TestNode) RETURN count(n) AS kept" '[{"kept":1}]'
check_batch "ROLLBACK discards the write" "START TRANSACTION
CREATE (:TempNode {id: 888})
ROLLBACK
MATCH (n:TempNode) RETURN count(n) AS undone" '[{"undone":0}]'

echo "== Errors"
check_status "invalid syntax" "INVALID QUERY SYNTAX" 42000
check_row_count "OFFSET without ORDER BY" "MATCH (n) RETURN 1 AS id LIMIT 10 OFFSET 5" 1
check_rows "property of a missing property is null" \
    "MATCH (n:Company) RETURN n.nonexistent_property.invalid AS invalid" '[{"invalid":null}]'
check_status "string plus integer" "RETURN 'string' + 123" 22G03

echo "== Graph patterns"
check_rows "multi-hop traversal" "MATCH (a)-[]->{1,3}(b) RETURN count(*) AS path_count" '[{"path_count":2}]'
check_rows "path length" "MATCH p = (a:Person)-[]->{1,3}(b) RETURN length(p) AS hops LIMIT 5" \
    '[{"hops":1},{"hops":1}]'
check_rows "OPTIONAL MATCH" \
    "MATCH (p:Person) OPTIONAL MATCH (p)-[:KNOWS]->(friend) RETURN p.name AS name, friend.name AS friend ORDER BY p.name" \
    '[{"name":"Alice","friend":"Bob"},{"name":"Bob","friend":null},{"name":"Charlie","friend":null},{"name":"David","friend":null}]'

echo "== Larger queries"
check_rows "LIMIT over a long FOR" "FOR i IN range(1, 1000) RETURN i AS item LIMIT 10" \
    '[{"item":1},{"item":2},{"item":3},{"item":4},{"item":5},{"item":6},{"item":7},{"item":8},{"item":9},{"item":10}]'
check_rows "FILTER then count" "FOR i IN range(1, 101) FILTER i % 2 = 0 RETURN count(i) AS even_count" \
    '[{"even_count":50}]'
check_rows "NEXT uses an earlier result" \
    "MATCH (p:Person) RETURN count(p) AS person_count NEXT RETURN person_count * 2 AS doubled" \
    '[{"doubled":8}]'

echo "== Deletion"
check_write "DELETE node" "MATCH (n:TestNode) DELETE n" \
    "MATCH (n:TestNode) RETURN count(n) AS total" '[{"total":0}]'
check_write "DELETE relationship" "MATCH ()-[r:KNOWS]->() DELETE r" \
    "MATCH ()-[r:KNOWS]->() RETURN count(r) AS total" '[{"total":0}]'
check_write "DETACH DELETE" "MATCH (n:Person {name: 'David'}) DETACH DELETE n" \
    "MATCH (n:Person {name: 'David'}) RETURN count(n) AS total" '[{"total":0}]'

report_checks
