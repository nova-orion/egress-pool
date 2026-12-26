#!/bin/sh
# Smoke test for the Gluetun pool. No VPN credentials needed: with the
# placeholder (IP-pinned) profiles the tunnels stay down, but every
# container still starts, its firewall/proxies listen, and Traefik's
# dynamic config loads. Up-state rotation (real exit IPs) needs real
# profiles + credentials.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
WORK=$(mktemp -d)
PASS=0; FAIL=0
ok()  { echo "  PASS: $*"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $*"; FAIL=$((FAIL+1)); }

cleanup() { docker compose -p vpn-smoke -f "$WORK/docker-compose.yml" down -v --remove-orphans >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT

cp "$ROOT/docker-compose.yml" "$WORK/docker-compose.yml"
cp -r "$ROOT/traefik" "$ROOT/profiles" "$WORK/"
# smoke runs: no host ports published, dummy creds
sed -i '/^    ports:$/,/^      - "/{ /ports:/d; /"8888:8888"/d; /"1080:1080"/d; }' "$WORK/docker-compose.yml"
grep -q 'OPENVPN_PASSWORD: ${OPENVPN_PASSWORD}' "$WORK/docker-compose.yml" || { echo "compose template drift"; exit 1; }
OPENVPN_USER=dummy OPENVPN_PASSWORD=dummy SHADOWSOCKS_PASSWORD=dummy docker compose -p vpn-smoke -f "$WORK/docker-compose.yml" up -d >/dev/null

echo "== waiting for containers =="
for i in $(seq 1 30); do
  [ "$(docker compose -p vpn-smoke -f "$WORK/docker-compose.yml" ps --format '{{.State}}' | grep -c '^running$')" -eq 3 ] && break
  sleep 2
done

for t in eu1 eu2; do
  if [ "$(docker inspect -f '{{.State.Status}}' "vpn-smoke-tunnel-$t-1" 2>/dev/null)" = running ]; then
    ok "tunnel-$t container running"
  else
    bad "tunnel-$t container not running"
  fi
  # health server on 9999 answers 200 (up) or 500 (down) — either proves it
  # is listening; wget exits 8 on HTTP 500. Poll: containers hit "running"
  # long before Gluetun finishes init (config chown, privilege drop, ...).
  rc=1
  for _ in $(seq 1 60); do
    rc=0; docker exec "vpn-smoke-tunnel-$t-1" wget -q -O /dev/null -T 5 http://127.0.0.1:9999/ 2>/dev/null || rc=$?
    { [ "$rc" -eq 0 ] || [ "$rc" -eq 8 ]; } && break
    sleep 2
  done
  if [ "$rc" -eq 0 ] || [ "$rc" -eq 8 ]; then ok "tunnel-$t health server responding (HTTP rc $rc)"; else bad "tunnel-$t health server not responding"; fi
  for p in 8888 1080 8388; do
    if docker exec "vpn-smoke-tunnel-$t-1" sh -c "nc -z -w 2 127.0.0.1 $p" 2>/dev/null; then
      ok "tunnel-$t proxy port $p listening"
    else
      bad "tunnel-$t proxy port $p not listening"
    fi
  done
done

if docker exec vpn-smoke-traefik-1 sh -c 'test -s /etc/traefik/dynamic/vpn-pool.yml'; then
  ok "traefik dynamic config mounted"
else
  bad "traefik dynamic config not mounted"
fi
echo "== result: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ] && echo "== smoke test PASSED ==" || { echo "== smoke test FAILED =="; exit 1; }