#!/bin/bash
set -e

echo "Starting geode server..."
timeout 15 ./zig-out/bin/geode serve --listen 127.0.0.1:3141 > >(grep -E "recvfrom got|Socket bound") 2>&1 &
PID=$!

sleep 3

echo "Sending test UDP packet..."
echo "test" | nc -u -w1 127.0.0.1 3141

sleep 3

# timeout passes the signal on to the server it started.
kill "$PID" 2>/dev/null || true

echo "Test complete"
