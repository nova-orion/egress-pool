#!/bin/sh
# smoke-test.sh — end-to-end test with STUB backends (no real VPN needed):
#   1. build the image
#   2. write a compose file: N stub tunnels + Traefik
#   3. bring the stack up
#   4. prove round-robin rotation across backends through the HTTP endpoint
#   5. prove the SOCKS5 endpoint reaches a backend
#   6. run the leak test in down-state inside a stub container
#   7. tear everything down
#
# Usage: test/smoke-test.sh [count] [-k]   (default count=2; -k keeps stack)
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
COUNT=2
KEEP=0
for a in "$@"; do
    case "$a" in
        -k) KEEP=1 ;;
        *[0-9]*) COUNT=$a ;;
    esac
done

WORK=$(mktemp -d)
cleanup() {
    if [ "$KEEP" = "1" ]; then
        echo "stack kept up: docker compose -p ovpn-smoke -f $WORK/docker-compose.yml down   (workdir: $WORK)"
    else
        docker compose -p ovpn-smoke -f "$WORK/docker-compose.yml" down -v --remove-orphans >/dev/null 2>&1 || true
        rm -rf "$WORK"
    fi
}
trap cleanup EXIT

echo "== 1. build image =="
docker build -q -t ovpn-pool:smoke "$ROOT" >/dev/null

echo "== 2. write compose (stub pool + traefik) =="
mkdir -p "$WORK/traefik/dynamic"

# Traefik dynamic config for the stub pool
{
    echo "tcp:"
    echo "  routers:"
    echo "    httpproxy: { entryPoints: [httpproxy], rule: \"ClientIP(\`0.0.0.0/0\`)\", service: ovpn-pool-http }"
    echo "    socks:     { entryPoints: [socks],     rule: \"ClientIP(\`0.0.0.0/0\`)\", service: ovpn-pool-socks }"
    echo "  services:"
    echo "    ovpn-pool-http:"
    echo "      loadBalancer:"
    echo "        servers:"
    i=1; while [ "$i" -le "$COUNT" ]; do echo "          - address: \"tunnel-stub$i:8888\""; i=$((i+1)); done
    echo "    ovpn-pool-socks:"
    echo "      loadBalancer:"
    echo "        servers:"
    i=1; while [ "$i" -le "$COUNT" ]; do echo "          - address: \"tunnel-stub$i:1080\""; i=$((i+1)); done
} > "$WORK/traefik/dynamic/ovpn-pool.yml"

# compose file
{
    echo "name: ovpn-smoke"
    echo "networks: { ovpn-pool-net: { driver: bridge } }"
    echo "services:"
    echo "  traefik:"
    echo "    image: traefik:v3.5"
    echo "    command:"
    echo "      - --providers.file.directory=/etc/traefik/dynamic"
    echo "      - --providers.file.watch=true"
    echo "      - --entrypoints.httpproxy.address=:8888"
    echo "      - --entrypoints.socks.address=:1080"
    echo "      - --api.dashboard=false"
    echo "      - --log.level=WARN"
    echo "    ports: [\"8888:8888\", \"1080:1080\"]"
    echo "    volumes: [\"$WORK/traefik/dynamic:/etc/traefik/dynamic:ro\"]"
    echo "    networks: [ovpn-pool-net]"
    echo "    security_opt: [no-new-privileges:true]"
    echo "    read_only: true"
    echo "    tmpfs: [/tmp]"
    i=1
    while [ "$i" -le "$COUNT" ]; do
        echo "  tunnel-stub$i:"
        echo "    image: ovpn-pool:smoke"
        echo "    environment: { TUNNEL_NAME: \"stub$i\", STUB: \"1\" }"
        echo "    cap_drop: [ALL]"
        echo "    cap_add: [NET_ADMIN, MKNOD]"
        echo "    security_opt: [no-new-privileges:true]"
        echo "    read_only: true"
        echo "    tmpfs: [/run, /tmp]"
        # IPv6 must be disabled via the orchestrator: /proc/sys is read-only
        # inside containers, so the image cannot do it itself (see entrypoint).
        echo "    sysctls: { net.ipv6.conf.all.disable_ipv6: \"1\", net.ipv6.conf.default.disable_ipv6: \"1\" }"
        echo "    networks: [ovpn-pool-net]"
        echo "    restart: unless-stopped"
        i=$((i+1))
    done
} > "$WORK/docker-compose.yml"

echo "== 3. bring up stack =="
docker compose -p ovpn-smoke -f "$WORK/docker-compose.yml" up -d 2>&1 | tail -2
# wait until each backend's status endpoint answers
i=1
while [ "$i" -le "$COUNT" ]; do
    n=0
    until docker exec "ovpn-smoke-tunnel-stub$i-1" wget -qO- http://127.0.0.1:8081/status.json >/dev/null 2>&1; do
        n=$((n+1))
        if [ "$n" -gt 30 ]; then echo "FAIL: stub$i never came up"; docker logs "ovpn-smoke-tunnel-stub$i-1" 2>&1 | tail -20; exit 1; fi
        sleep 1
    done
    echo "  stub$i up"
    i=$((i+1))
done
sleep 3  # let Traefik pick up the file-provider config

echo "== 4. rotation test through HTTP endpoint =="
# Each stub serves /echo (= its own name) on its own loopback; tinyproxy
# fetches it from inside the backend netns. Requests through Traefik must
# land on different backends round-robin.
SEEN=""
i=0
while [ "$i" -lt 12 ]; do
    body=$(curl -sS -m 5 -x http://127.0.0.1:8888 "http://127.0.0.1:9999/echo" 2>/dev/null || true)
    [ -n "$body" ] && SEEN="$SEEN $body"
    i=$((i+1))
done
echo "responses seen:$SEEN"
# count only responses that look like stub backend names (stub<N>)
distinct=$(echo "$SEEN" | tr ' ' '\n' | grep -E '^stub[0-9]+$' | sort -u | grep -c . || true)
if [ "$distinct" -ge 2 ]; then
    echo "PASS: rotation across $distinct distinct backends"
else
    echo "FAIL: rotation not observed (distinct=$distinct)"
    exit 1
fi

echo "== 5. SOCKS5 endpoint test =="
body=$(curl -sS -m 5 --socks5 127.0.0.1:1080 "http://127.0.0.1:9999/echo" 2>/dev/null || true)
if [ -n "$body" ]; then
    echo "PASS: SOCKS5 endpoint reachable (served by: $body)"
else
    echo "FAIL: SOCKS5 endpoint"
    exit 1
fi

echo "== 6. leak test (down-state) inside a stub container =="
C=$(docker ps -q -f name=ovpn-smoke-tunnel-stub1 | head -n1)
docker exec "$C" /usr/local/bin/leak-test.sh down

echo ""
echo "== smoke test PASSED =="