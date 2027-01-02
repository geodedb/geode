#!/usr/bin/env bash
# Dataset integration tests for Geode
# This script runs tests with loaded datasets

set -e

echo "Dataset integration tests..."
# Check if dataset is loaded or if we should skip
if [ "$GEODE_DATASET" != "1" ]; then
    echo "SKIPPED: the dataset integration tests did not run (set GEODE_DATASET=1 to run them)"
    exit 0
fi

# Get the script directory
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$( cd "$SCRIPT_DIR/.." && pwd )"
cd "$PROJECT_ROOT"

# Always a server of this script's own: the loader writes to the default graph.
source "$SCRIPT_DIR/lib/throwaway_server.sh"
start_throwaway_server

# Load the dataset; a failure to load it fails the run.
echo "Loading example dataset..."
GEODE_ADMIN_USERNAME=geode GEODE_DEFAULT_PASSWORD="$TS_PASSWORD" \
    ./scripts/load_example_dataset.sh --port "$TS_PORT"

# Run integration tests that require datasets
echo "Running dataset-dependent integration tests..."

# Test 1: Social network queries
echo "Testing social network queries..."
gq "MATCH (u:User) RETURN COUNT(u) as count"

# Test 2: Graph traversal
echo "Testing graph traversal..."
gq "MATCH (u:User)-[:FOLLOWS]->(f:User) RETURN u.username, f.username LIMIT 5"

# Test 3: Complex patterns
echo "Testing complex patterns..."
gq "MATCH (u:User)-[:POSTED]->(p:Post) WHERE p.created_at > date('2024-01-01') RETURN u.username, p.content LIMIT 5"

echo "Dataset integration tests completed"
