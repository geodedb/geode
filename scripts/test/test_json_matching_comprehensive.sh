#!/bin/sh
set -eu
# Queries go to a server of this script's own.
source "$(dirname "${BASH_SOURCE[0]:-$0}")/../lib/throwaway_server.sh"
start_throwaway_server

echo "===== Comprehensive JSON Matching Test ====="
echo ""

rm -f /tmp/geode_catalog.dat

echo "Test 1: Simple count query"
echo "RETURN 1 AS count" | gq --format json -
echo ""

echo "Test 2: Multiple values"
echo "RETURN 1 AS a, 2 AS b, 3 AS c" | gq --format json -
echo ""

echo "Test 3: String values"
echo "RETURN 'Alice' AS name, 30 AS age" | gq --format json -
echo ""

echo "Test 4: batch-update-properties simulation"
gq "MATCH (n) DELETE n"
gq "CREATE (:User {name: 'Alice'}), (:User {name: 'Bob', age: 25})"
gq --format json "MATCH (u:User) WHERE u.age IS NULL SET u.age = 0 RETURN count(u)"
echo ""

echo "Test 5: Multiple rows"
gq --format json "MATCH (u:User) RETURN u.name AS name, u.age AS age"
echo ""

echo "===== All tests completed ====="
