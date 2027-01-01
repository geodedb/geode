#!/bin/sh
set -eu
# Queries go to a server of this script's own.
source "$(dirname "${BASH_SOURCE[0]:-$0}")/../lib/throwaway_server.sh"
start_throwaway_server

rm -f /tmp/geode_catalog.dat

echo "Testing DROP INDEX with scoped keys..."
echo ""

echo "5. DROP INDEX idx (should remove Person:idx):"
gq "DROP INDEX idx"
exitcode5=$?
echo "Exit code: $exitcode5"
echo ""

echo "6. Try to create idx on :Person(age) again - SHOULD SUCCEED (Person:idx was dropped):"
gq "CREATE INDEX idx ON :Person (age)"
exitcode6=$?
echo "Exit code: $exitcode6"
echo ""

echo "7. SHOW INDEXES to verify state:"
gq --format json "SHOW INDEXES"
echo ""

echo "8. DROP INDEX idx again (should now remove Person:idx on age property):"
gq "DROP INDEX idx"
exitcode8=$?
echo "Exit code: $exitcode8"
