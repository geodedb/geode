#!/bin/bash
set -euo pipefail

# Start packet capture
timeout 15 tcpdump -i lo -n udp port 3141 2>&1 &
TCPDUMP_PID=$!

sleep 2

# Start geode server
timeout 15 ./zig-out/bin/geode serve --listen 127.0.0.1:3141 > >(grep -E "recvfrom got") 2>&1 &
GEODE_PID=$!

sleep 3

# Run quic-go client
echo "Running QUIC client..."
timeout 10 go run test_quic_connection.go 2>&1

sleep 3

# Cleanup
# timeout passes the signal on to the processes it started.
kill "$TCPDUMP_PID" 2>/dev/null || true
kill "$GEODE_PID" 2>/dev/null || true

echo "Test complete"
