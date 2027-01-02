#!/usr/bin/env bash
# Focused Database Integration Tests - Testing working functionality

set -e

echo "=== Focused Geode Database Tests ==="
echo

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
NC='\033[0m'

TESTS_PASSED=0
TESTS_FAILED=0

# Test function
run_test() {
    local name="$1"
    local cmd="$2"
    local pattern="$3"

    echo -n "Testing $name... "
    if [ -n "$pattern" ]; then
        if eval "$cmd" 2>&1 | grep -q "$pattern"; then
            echo -e "${GREEN}PASS${NC}"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            echo -e "${RED}FAIL${NC}"
            TESTS_FAILED=$((TESTS_FAILED + 1))
        fi
    else
        if eval "$cmd" > /dev/null 2>&1; then
            echo -e "${GREEN}PASS${NC}"
            TESTS_PASSED=$((TESTS_PASSED + 1))
        else
            echo -e "${RED}FAIL${NC}"
            TESTS_FAILED=$((TESTS_FAILED + 1))
        fi
    fi
}

# Build first
echo "Building Geode..."
make build > /dev/null 2>&1
# Queries go to a server of this script's own.
source "$(dirname "${BASH_SOURCE[0]:-$0}")/lib/throwaway_server.sh"
start_throwaway_server

# Test 1: Basic Data Types
echo -e "${BLUE}=== Basic Data Types ===${NC}"

run_test "Integer values" \
    "gq 'RETURN 42 AS answer'" \
    '"answer":42'

run_test "Floating point" \
    "gq 'RETURN 3.14159 AS pi'" \
    '"pi":3.14159'

run_test "Boolean values" \
    "gq 'RETURN true AS bool_true, false AS bool_false'" \
    '"bool_true":true'

run_test "NULL values" \
    "gq 'RETURN null AS null_val'" \
    '"null_val":null'

echo

# Test 2: Arithmetic Operations
echo -e "${BLUE}=== Arithmetic Operations ===${NC}"

run_test "Addition" \
    "gq 'RETURN 2 + 3 AS sum'" \
    '"sum":5'

run_test "Subtraction" \
    "gq 'RETURN 10 - 4 AS diff'" \
    '"diff":6'

run_test "Multiplication" \
    "gq 'RETURN 6 * 7 AS product'" \
    '"product":42'

run_test "Division" \
    "gq 'RETURN 15 / 3 AS quotient'" \
    '"quotient":5'

echo

# Test 3: Comparison Operations
echo -e "${BLUE}=== Comparison Operations ===${NC}"

run_test "Equality" \
    "gq 'RETURN 5 = 5 AS equal'" \
    '"equal":true'

run_test "Inequality" \
    "gq 'RETURN 5 <> 3 AS not_equal'" \
    '"not_equal":true'

run_test "Greater than" \
    "gq 'RETURN 10 > 5 AS greater'" \
    '"greater":true'

run_test "Less than or equal" \
    "gq 'RETURN 3 <= 5 AS less_or_equal'" \
    '"less_or_equal":true'

echo

# Test 4: Logical Operations
echo -e "${BLUE}=== Logical Operations ===${NC}"

run_test "AND operation" \
    "gq 'RETURN true AND true AS and_result'" \
    '"and_result":true'

run_test "OR operation" \
    "gq 'RETURN false OR true AS or_result'" \
    '"or_result":true'

run_test "NOT operation" \
    "gq 'RETURN NOT false AS not_result'" \
    '"not_result":true'

echo

# Test 5: Mathematical Functions
echo -e "${BLUE}=== Mathematical Functions ===${NC}"

run_test "ABS function" \
    "gq 'RETURN abs(-42) AS absolute'" \
    '"absolute":42'

run_test "ROUND function" \
    "gq 'RETURN round(3.7) AS rounded'" \
    '"rounded":4'

run_test "MIN function" \
    "gq 'RETURN min(5, 3) AS minimum'" \
    '"minimum":3'

run_test "MAX function" \
    "gq 'RETURN max(5, 3) AS maximum'" \
    '"maximum":5'

echo

# Test 6: Simple Node Operations (without string properties)
echo -e "${BLUE}=== Simple Node Operations ===${NC}"

run_test "Create node with integer property" \
    "gq 'CREATE (n:Person {age: 30})'"

run_test "Create node with multiple properties" \
    "gq 'CREATE (n:Person {age: 25, score: 95})'"

run_test "Match nodes" \
    "gq 'MATCH (n) RETURN count(n) AS node_count'" \
    '"node_count":'

run_test "Match with label" \
    "gq 'MATCH (p:Person) RETURN count(p) AS person_count'" \
    '"person_count":'

echo

# Test 7: Property Operations
echo -e "${BLUE}=== Property Operations ===${NC}"

run_test "Match with property filter" \
    "gq 'MATCH (p:Person) WHERE p.age > 25 RETURN count(p) AS older_count'" \
    '"older_count":'

run_test "Set property" \
    "gq 'MATCH (p:Person) WHERE p.age = 30 SET p.updated = true'"

run_test "Update property" \
    "gq 'MATCH (p:Person) WHERE p.age = 25 SET p.age = 26'"

echo

# Test 8: Aggregation Functions
echo -e "${BLUE}=== Aggregation Functions ===${NC}"

run_test "COUNT aggregation" \
    "gq 'MATCH (p:Person) RETURN count(p) AS total'" \
    '"total":'

run_test "SUM aggregation" \
    "gq 'MATCH (p:Person) RETURN sum(p.age) AS total_age'" \
    '"total_age":'

run_test "AVG aggregation" \
    "gq 'MATCH (p:Person) RETURN avg(p.age) AS avg_age'" \
    '"avg_age":'

run_test "MIN/MAX aggregation" \
    "gq 'MATCH (p:Person) RETURN min(p.age) AS min_age, max(p.age) AS max_age'" \
    '"min_age":'

echo

# Test 9: Ordering and Limiting
echo -e "${BLUE}=== Ordering and Limiting ===${NC}"

run_test "ORDER BY" \
    "gq 'MATCH (p:Person) RETURN p.age ORDER BY p.age'" \
    '"age":'

run_test "LIMIT" \
    "gq 'MATCH (p:Person) RETURN p.age LIMIT 1'" \
    '"age":'

run_test "ORDER BY with LIMIT" \
    "gq 'MATCH (p:Person) RETURN p.age ORDER BY p.age DESC LIMIT 1'" \
    '"age":'

echo

# Test 10: Set Operations
echo -e "${BLUE}=== Set Operations ===${NC}"

run_test "UNION" \
    "gq 'RETURN 1 AS x UNION RETURN 2 AS x'" \
    '"x":'

run_test "UNION ALL" \
    "gq 'RETURN 1 AS x UNION ALL RETURN 1 AS x'" \
    '"x":1'

echo

# Test 11: Error Handling
echo -e "${BLUE}=== Error Handling ===${NC}"

echo -n "Testing invalid syntax... "
if gq 'INVALID QUERY' 2>&1 | grep -q "error"; then
    echo -e "${GREEN}PASS${NC}"
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    echo -e "${RED}FAIL${NC}"
    TESTS_FAILED=$((TESTS_FAILED + 1))
fi

echo -n "Testing unordered pagination... "
if gq 'MATCH (n) RETURN n LIMIT 5 OFFSET 2' 2>&1 | grep -q "US001"; then
    echo -e "${GREEN}PASS${NC}"
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    echo -e "${RED}FAIL${NC}"
    TESTS_FAILED=$((TESTS_FAILED + 1))
fi

echo

# Test 12: Cleanup
echo -e "${BLUE}=== Cleanup ===${NC}"

run_test "Delete all nodes" \
    "gq 'MATCH (n) DETACH DELETE n'"

run_test "Verify cleanup" \
    "gq 'MATCH (n) RETURN count(n) AS remaining'" \
    '"remaining":0'

echo

# Summary
echo -e "${BLUE}=== Summary ===${NC}"
echo "Tests passed: $TESTS_PASSED"
echo "Tests failed: $TESTS_FAILED"
echo "Total tests: $((TESTS_PASSED + TESTS_FAILED))"

if [ $TESTS_FAILED -eq 0 ]; then
    echo -e "${GREEN}All focused database tests passed!${NC}"
    exit 0
else
    echo -e "${RED}Some tests failed${NC}"
    exit 1
fi
