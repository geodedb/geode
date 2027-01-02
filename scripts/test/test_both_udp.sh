#!/bin/bash
set -euo pipefail

# Start geode server
timeout 15 ./zig-out/bin/geode serve --listen 127.0.0.1:3141 > >(grep -E "recvfrom got") 2>&1 &
PID=$!

sleep 3

echo "=== Test 1: netcat ==="
echo "test1" | nc -u -w1 127.0.0.1 3141
sleep 1

echo "=== Test 2: raw Go UDP ==="
go run tests/quic_tests/test_raw_udp.go
sleep 1

echo "=== Test 3: quic-go (will timeout) ==="
timeout 8 go run tests/quic_tests/test_quic_connection.go 2>&1 || echo "QUIC test timed out or failed"

sleep 2

# timeout passes the signal on to the server it started.
kill "$PID" 2>/dev/null || true

echo "Test complete"
