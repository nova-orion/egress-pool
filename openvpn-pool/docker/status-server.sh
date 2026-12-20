#!/bin/sh
# status-server.sh — per-container health/status endpoint.
#
# Serves JSON at http://<container>:STATUS_PORT/status.json:
#   {"tunnel":"up|down","exit_ip":"...","proxy_http":8888,"proxy_socks":1080,
#    "checked_at":"...","echo_url":"..."}
#   
# When the tunnel is up, the exit IP is verified by fetching ECHO_URL
# *through* the local tinyproxy — i.e. through the actual tunnel path.
# A stale/failed check marks the tunnel down even if the openvpn process
# is alive, which is what orchestrators and operators should alert on.
set -u

PORT="${1:-8081}"
ECHO_URL="${2:-https://api.ipify.org}"
RUN=/run/ovpn-pool
WWW=/run/www
INTERVAL="${STATUS_INTERVAL:-10}"

mkdir -p "$WWW"

write_status() {
    status="$1"; ip="$2"
    cat > "$WWW/status.json" <<EOF
{"tunnel":"$status","exit_ip":"$ip","proxy_http":${PROXY_HTTP_PORT:-8888},"proxy_socks":${PROXY_SOCKS_PORT:-1080},"checked_at":"$(date -u +%Y-%m-%dT%H:%M:%SZ)","echo_url":"$ECHO_URL"}
EOF
}

# serve status.json (mini-http nc loop; see script header for why)
/usr/local/bin/mini-http.sh "$PORT" "$WWW/status.json" &
httpd_pid=$!

while true; do
    if [ -f "$RUN/tunnel.up" ]; then
        # fetch through tinyproxy → through the tunnel
        ip=$(curl -s --max-time 8 -x 127.0.0.1:${PROXY_HTTP_PORT:-8888} "$ECHO_URL" 2>/dev/null | tr -d '[:space:]')
        case "$ip" in
            ""|*[!0-9.a-fA-F:]*) write_status down "" ;;
            *)                   write_status up "$ip" ;;
        esac
    else
        write_status down ""
    fi
    sleep "$INTERVAL"
done