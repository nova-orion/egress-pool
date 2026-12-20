#!/bin/sh
# mini-http.sh — minimal one-connection-at-a-time HTTP file server.
# Serves FILE as the response body for every request on PORT (busybox nc
# loop). Intended for low-traffic health/status endpoints and the stub
# echo server — not a general web server. No extra packages, no privilege
# dropping needed (runs under the container's root, which cap_drop ALL
# already confines).
#
# Usage: mini-http.sh <port> <file>
set -u

PORT="${1:?usage: mini-http.sh <port> <file>}"
FILE="${2:?usage: mini-http.sh <port> <file>}"

while true; do
    {
        printf 'HTTP/1.0 200 OK\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\n'
        cat "$FILE" 2>/dev/null || printf '{"tunnel":"down","exit_ip":"","error":"no status yet"}'
    } | nc -l -p "$PORT" >/dev/null 2>&1
done