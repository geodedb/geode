#!/usr/bin/env bash
# Test edge creation and querying

set -e

echo "=== Testing Edge Creation and Querying ==="
echo

# Build first
echo "Building Geode..."
make build > /dev/null 2>&1
# Queries go to a server of this script's own.
source "$(dirname "${BASH_SOURCE[0]:-$0}")/../lib/throwaway_server.sh"
start_throwaway_server

echo "1. Creating simple nodes..."
timeout 3 gq 'CREATE (a), (b)'
echo "   Status: Success"

echo "2. Creating nodes with labels..."
timeout 3 gq 'CREATE (p:Person), (c:Company)'
echo "   Status: Success"

echo "3. Creating nodes with properties..."
timeout 3 gq 'CREATE (p {age: 30}), (q {score: 95})'
echo "   Status: Success"

echo "4. Creating simple edge..."
timeout 3 gq 'CREATE (a)-[:KNOWS]->(b)'
echo "   Status: Success"

echo "5. Creating edge with properties..."
timeout 3 gq 'CREATE (x)-[:WORKS_AT {since: 2020}]->(y)'
echo "   Status: Success"

echo "6. Creating complex pattern..."
timeout 3 gq 'CREATE (alice:Person {age: 25})-[:WORKS_AT {since: 2020}]->(tech:Company {size: 100})'
echo "   Status: Success"

echo
echo "=== Querying Created Graph ==="

echo "7. Counting all nodes..."
timeout 3 gq 'MATCH (n) RETURN count(n) AS node_count' | grep node_count
echo

echo "8. Counting all edges..."
timeout 3 gq 'MATCH ()-[r]->() RETURN count(r) AS edge_count' | grep edge_count
echo

echo "9. Finding KNOWS relationships..."
timeout 3 gq 'MATCH (a)-[r:KNOWS]->(b) RETURN count(r) AS knows_count' | grep knows_count
echo

echo "10. Finding WORKS_AT relationships..."
timeout 3 gq 'MATCH (a)-[r:WORKS_AT]->(b) RETURN count(r) AS works_count' | grep works_count
echo

echo "=== Edge Creation Test Complete ==="
