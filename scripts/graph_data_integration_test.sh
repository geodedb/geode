#!/usr/bin/env bash
# Graph data: vertices, edges, properties, traversal, aggregation, deletion.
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

echo "== Vertex creation"
check_write "delete on an empty graph" "MATCH (n) DETACH DELETE n" "$nodes" '[{"total":0}]'
check_write "simple vertex" "CREATE (n)" "$nodes" '[{"total":1}]'
check_write "vertex with label" "CREATE (p:Person)" "$nodes" '[{"total":2}]'
check_write "vertex with properties" "CREATE (p:Person {name: 'Alice', age: 30})" "$nodes" '[{"total":3}]'
check_write "vertex with two labels" \
    "CREATE (p:Person:Employee {name: 'Bob', age: 25, department: 'Engineering'})" \
    "MATCH (p:Employee) RETURN p.name AS name, p.department AS department" \
    '[{"name":"Bob","department":"Engineering"}]'
check_write "vertex with several property types" \
    "CREATE (c:Company {name: 'TechCorp', founded: 2010, employees: 500, active: true})" \
    "MATCH (c:Company) RETURN c.founded AS founded, c.employees AS employees, c.active AS active" \
    '[{"founded":2010,"employees":500,"active":true}]'

echo "== Vertex queries"
check_rows "count all vertices" "$nodes" '[{"total":5}]'
check_rows "find by label" "MATCH (p:Person) RETURN count(p) AS person_count" '[{"person_count":3}]'
check_rows "find by property" "MATCH (p:Person {name: 'Alice'}) RETURN p.name AS name" '[{"name":"Alice"}]'
check_rows "property comparison" "MATCH (p:Person) WHERE p.age > 25 RETURN p.name AS name" '[{"name":"Alice"}]'
check_rows "return properties in order" \
    "MATCH (p:Person) WHERE p.name IS NOT NULL RETURN p.name AS name, p.age AS age ORDER BY p.name" \
    '[{"name":"Alice","age":30},{"name":"Bob","age":25}]'

echo "== Edge creation"
check_write "simple edge" \
    "MATCH (a:Person {name: 'Alice'}), (b:Person {name: 'Bob'}) CREATE (a)-[:KNOWS]->(b)" \
    "$edges" '[{"total":1}]'
check_write "edge with properties" \
    "MATCH (p:Person {name: 'Alice'}), (c:Company {name: 'TechCorp'}) CREATE (p)-[:WORKS_AT {since: 2020, position: 'Engineer'}]->(c)" \
    "MATCH ()-[r:WORKS_AT]->() RETURN r.since AS since, r.position AS position" \
    '[{"since":2020,"position":"Engineer"}]'
check_write "edges in both directions" \
    "MATCH (a:Person {name: 'Alice'}), (b:Person {name: 'Bob'}) CREATE (a)-[:COLLABORATES_WITH]->(b), (b)-[:COLLABORATES_WITH]->(a)" \
    "$edges" '[{"total":4}]'

echo "== Edge queries"
check_rows "find relationships" \
    "MATCH (a)-[r:KNOWS]->(b) RETURN a.name AS from_name, b.name AS to_name" \
    '[{"from_name":"Alice","to_name":"Bob"}]'
check_rows "relationship properties" \
    "MATCH (p)-[r:WORKS_AT]->(c) RETURN p.name AS person, c.name AS company, r.position AS role" \
    '[{"person":"Alice","company":"TechCorp","role":"Engineer"}]'
check_rows "count relationships" "$edges" '[{"total":4}]'
check_row_set "relationship types" "MATCH ()-[r]->() RETURN DISTINCT type(r) AS rel_type" \
    '{"rel_type":"KNOWS"}' '{"rel_type":"WORKS_AT"}' '{"rel_type":"COLLABORATES_WITH"}'

echo "== Traversal"
for statement in \
    "CREATE (:Person {name: 'Charlie', age: 35})" \
    "CREATE (:Person {name: 'Diana', age: 28})" \
    "MATCH (b:Person {name: 'Bob'}), (c:Person {name: 'Charlie'}) CREATE (b)-[:KNOWS]->(c)" \
    "MATCH (c:Person {name: 'Charlie'}), (d:Person {name: 'Diana'}) CREATE (c)-[:KNOWS]->(d)" \
    "MATCH (b:Person {name: 'Bob'}), (c:Company) CREATE (b)-[:WORKS_AT]->(c)"; do
    gq "$statement" >/dev/null 2>&1
done

check_row_set "one hop" \
    "MATCH (a:Person)-[:KNOWS]->(b:Person) RETURN a.name AS source, b.name AS target" \
    '{"source":"Alice","target":"Bob"}' '{"source":"Bob","target":"Charlie"}' \
    '{"source":"Charlie","target":"Diana"}'
check_row_set "two hops" \
    "MATCH (a:Person)-[:KNOWS]->(b:Person)-[:KNOWS]->(c:Person) RETURN a.name AS first_name, b.name AS second_name, c.name AS third_name" \
    '{"first_name":"Alice","second_name":"Bob","third_name":"Charlie"}' \
    '{"first_name":"Bob","second_name":"Charlie","third_name":"Diana"}'
check_row_set "one or two hops" \
    "MATCH (a:Person)-[:KNOWS]->{1,2}(b:Person) RETURN DISTINCT a.name AS source, b.name AS target" \
    '{"source":"Alice","target":"Bob"}' '{"source":"Alice","target":"Charlie"}' \
    '{"source":"Bob","target":"Charlie"}' '{"source":"Bob","target":"Diana"}' \
    '{"source":"Charlie","target":"Diana"}'
check_rows "reachable pairs" \
    "MATCH (a:Person)-[]->{1,4}(b:Person) WHERE a <> b RETURN DISTINCT a.name AS source, b.name AS target NEXT RETURN count(*) AS pairs" \
    '[{"pairs":7}]'

echo "== Patterns"
check_row_set "mutual connections" \
    "MATCH (a:Person)-[:COLLABORATES_WITH]->(b:Person), (b)-[:COLLABORATES_WITH]->(a) RETURN a.name AS person1, b.name AS person2" \
    '{"person1":"Alice","person2":"Bob"}' '{"person1":"Bob","person2":"Alice"}'
check_row_set "same employer" \
    "MATCH (p1:Person)-[:WORKS_AT]->(c:Company)<-[:WORKS_AT]-(p2:Person) WHERE p1 <> p2 RETURN p1.name AS person1, p2.name AS person2, c.name AS company" \
    '{"person1":"Alice","person2":"Bob","company":"TechCorp"}' \
    '{"person1":"Bob","person2":"Alice","company":"TechCorp"}'
check_rows "isolated vertices" \
    "MATCH (n) WHERE NOT EXISTS { MATCH (n)-[]-() } RETURN count(n) AS isolated" '[{"isolated":2}]'
check_rows "degree of each person" \
    "MATCH (p:Person)-[r]-() RETURN p.name AS person, count(r) AS degree GROUP BY person ORDER BY person" \
    '[{"person":"Alice","degree":4},{"person":"Bob","degree":5},{"person":"Charlie","degree":2},{"person":"Diana","degree":1}]'

echo "== Modification"
alice="MATCH (p:Person {name: 'Alice'})"
check_write "update vertex property" "$alice SET p.age = 31" "$alice RETURN p.age AS age" '[{"age":31}]'
check_write "add vertex property" "MATCH (p:Person {name: 'Bob'}) SET p.city = 'San Francisco'" \
    "MATCH (p:Person {name: 'Bob'}) RETURN p.city AS city" '[{"city":"San Francisco"}]'
check_write "update edge property" "MATCH (a)-[r:WORKS_AT]->(c) SET r.salary = 75000" \
    "MATCH ()-[r:WORKS_AT]->() WHERE r.salary = 75000 RETURN count(r) AS total" '[{"total":2}]'

echo "== Deletion"
check_write "delete one edge" "$alice MATCH (p)-[r:COLLABORATES_WITH]->() DELETE r" \
    "MATCH ()-[r:COLLABORATES_WITH]->() RETURN count(r) AS total" '[{"total":1}]'
check_write "delete vertex with edges" "MATCH (p:Person {name: 'Diana'}) DETACH DELETE p" \
    "MATCH (p:Person {name: 'Diana'}) RETURN count(p) AS total" '[{"total":0}]'

echo "== Aggregation"
check_row_set "count by label" "MATCH (n) RETURN labels(n) AS label, count(n) AS total GROUP BY label" \
    '{"label":[],"total":1}' '{"label":["Person"],"total":3}' \
    '{"label":["Person","Employee"],"total":1}' '{"label":["Company"],"total":1}'
check_rows "average age" "MATCH (p:Person) WHERE p.age > 25 RETURN avg(p.age) AS avg_age" '[{"avg_age":33}]'
check_rows "youngest and oldest" \
    "MATCH (p:Person) WHERE p.age IS NOT NULL RETURN min(p.age) AS youngest, max(p.age) AS oldest" \
    '[{"youngest":25,"oldest":35}]'
check_row_set "relationship type distribution" \
    "MATCH ()-[r]->() RETURN type(r) AS rel_type, count(r) AS total GROUP BY rel_type" \
    '{"rel_type":"KNOWS","total":2}' '{"rel_type":"WORKS_AT","total":2}' \
    '{"rel_type":"COLLABORATES_WITH","total":1}'

echo "== Errors"
check_rows "no such vertex" "MATCH (p:Person {name: 'NonExistent'}) RETURN p.name AS name" '[]'
check_rows "missing property is null" "$alice RETURN p.nonexistent_property AS prop" '[{"prop":null}]'
check_rows "type mismatch matches nothing" \
    "MATCH (p:Person) WHERE p.age = 'not_a_number' RETURN p.name AS name" '[]'

echo "== Cleanup"
check_write "remove all data" "MATCH (n) DETACH DELETE n" "$nodes" '[{"total":0}]'

report_checks
