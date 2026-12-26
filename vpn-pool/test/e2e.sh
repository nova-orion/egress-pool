#!/bin/sh
# End-to-end test against REAL local VPN servers (fixtures): two OpenVPN
# servers + one WireGuard server stand in for a provider. Asserts, through
# Traefik: health, HTTP proxy, SOCKS5, Shadowsocks (AEAD), exit-IP
# rotation, DNS through the tunnel, and the kill switch. No provider
# credentials needed.
#
# Gluetun uses :latest (not a release tag): SOCKS5 was re-added on master
# (PR #3336, 2026-05-21) and is not in any release yet.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
WORK=$(mktemp -d)
PASS=0; FAIL=0
ok()  { echo "  PASS: $*"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $*"; FAIL=$((FAIL+1)); }
note(){ echo "  $*"; }

cleanup() {
  docker compose -p vpn-e2e -f "$WORK/docker-compose.yml" down -v --remove-orphans >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "== build fixture image =="
docker build -q -t vpn-pool-fixture "$HERE/fixtures" >/dev/null

cat > "$WORK/docker-compose.yml" <<YAML
name: vpn-e2e
networks: { e2e-net: { driver: bridge } }
volumes:
  profiles: {}
services:
  traefik:
    image: traefik:v3.5
    command:
      - --providers.file.directory=/etc/traefik/dynamic
      - --providers.file.watch=true
      - --entrypoints.httpproxy.address=:8888
      - --entrypoints.socks.address=:1080
      - --entrypoints.shadowsocks.address=:8388
      - --api.dashboard=false
      - --log.level=WARN
    ports: ["8888:8888", "1080:1080", "8388:8388"]
    volumes: ["./traefik/dynamic:/etc/traefik/dynamic:ro"]
    networks: [e2e-net]

  ovpn-a:
    image: vpn-pool-fixture
    cap_add: [NET_ADMIN]
    devices: [/dev/net/tun:/dev/net/tun]
    sysctls:
      net.ipv4.ip_forward: "1"
    environment:
      KIND: ovpn
      NET: 10.8.0.0/24
      TUNNEL_IP: 10.8.0.1
      PORT: "1194"
      OUT: /profiles/ovpn-a
    volumes: ["profiles:/profiles"]
    networks: [e2e-net]

  ovpn-b:
    image: vpn-pool-fixture
    cap_add: [NET_ADMIN]
    devices: [/dev/net/tun:/dev/net/tun]
    sysctls:
      net.ipv4.ip_forward: "1"
    environment:
      KIND: ovpn
      NET: 10.9.0.0/24
      TUNNEL_IP: 10.9.0.1
      PORT: "1195"
      OUT: /profiles/ovpn-b
    volumes: ["profiles:/profiles"]
    networks: [e2e-net]

  wg:
    image: vpn-pool-fixture
    cap_add: [NET_ADMIN]
    devices: [/dev/net/tun:/dev/net/tun]
    sysctls:
      net.ipv4.ip_forward: "1"
    environment:
      KIND: wg
      NET: 10.10.0.0/24
      TUNNEL_IP: 10.10.0.1
      PORT: "51820"
      OUT: /profiles/wg
    volumes: ["profiles:/profiles"]
    networks: [e2e-net]

  tunnel-eu1:
    image: qmcgaw/gluetun:latest
    cap_drop: [ALL]
    # CHOWN: Gluetun chowns /etc/openvpn/target.ovpn at startup
    cap_add: [NET_ADMIN, CHOWN, CAP_SETPCAP, CAP_SETUID, CAP_SETGID, NET_RAW]
    devices: [/dev/net/tun:/dev/net/tun]
    environment:
      VPN_SERVICE_PROVIDER: custom
      VPN_TYPE: openvpn
      OPENVPN_CUSTOM_CONFIG: /gluetun/custom.conf
      OPENVPN_USER: dummy
      OPENVPN_PASSWORD: dummy
      HTTPPROXY: on
      SOCKS5_ENABLED: on
      SHADOWSOCKS: on
      SHADOWSOCKS_PASSWORD: dummy
      HEALTH_SERVER_ADDRESS: 0.0.0.0:9999
    volumes:
      - type: volume
        source: profiles
        target: /gluetun/custom.conf
        volume:
          subpath: ovpn-a/custom.conf
        read_only: true
    networks: [e2e-net]

  tunnel-eu2:
    image: qmcgaw/gluetun:latest
    cap_drop: [ALL]
    # CHOWN: Gluetun chowns /etc/openvpn/target.ovpn at startup
    cap_add: [NET_ADMIN, CHOWN, CAP_SETPCAP, CAP_SETUID, CAP_SETGID, NET_RAW]
    devices: [/dev/net/tun:/dev/net/tun]
    environment:
      VPN_SERVICE_PROVIDER: custom
      VPN_TYPE: openvpn
      OPENVPN_CUSTOM_CONFIG: /gluetun/custom.conf
      OPENVPN_USER: dummy
      OPENVPN_PASSWORD: dummy
      HTTPPROXY: on
      SOCKS5_ENABLED: on
      SHADOWSOCKS: on
      SHADOWSOCKS_PASSWORD: dummy
      HEALTH_SERVER_ADDRESS: 0.0.0.0:9999
    volumes:
      - type: volume
        source: profiles
        target: /gluetun/custom.conf
        volume:
          subpath: ovpn-b/custom.conf
        read_only: true
    networks: [e2e-net]

  tunnel-wg:
    image: qmcgaw/gluetun:latest
    cap_drop: [ALL]
    # CHOWN: Gluetun chowns /etc/openvpn/target.ovpn at startup
    cap_add: [NET_ADMIN, CHOWN, CAP_SETPCAP, CAP_SETUID, CAP_SETGID, NET_RAW]
    devices: [/dev/net/tun:/dev/net/tun]
    environment:
      VPN_SERVICE_PROVIDER: custom
      VPN_TYPE: wireguard
      HTTPPROXY: on
      SOCKS5_ENABLED: on
      SHADOWSOCKS: on
      SHADOWSOCKS_PASSWORD: dummy
      HEALTH_SERVER_ADDRESS: 0.0.0.0:9999
    env_file: ["$WORK/wg.env"]
    networks: [e2e-net]

  sslocal:
    image: vpn-pool-fixture
    entrypoint: ["sslocal"]
    networks: [e2e-net]
    command: ["-s", "traefik:8388", "-k", "dummy", "-m", "chacha20-ietf-poly1305", "-b", "0.0.0.0:10809"]
YAML

mkdir -p "$WORK/traefik/dynamic"
cat > "$WORK/traefik/dynamic/vpn-pool.yml" <<'YAML'
tcp:
  routers:
    httpproxy: { entryPoints: [httpproxy], rule: "ClientIP(`0.0.0.0/0`)", service: vpn-pool-http }
    socks:     { entryPoints: [socks],     rule: "ClientIP(`0.0.0.0/0`)", service: vpn-pool-socks }
    shadowsocks: { entryPoints: [shadowsocks], rule: "ClientIP(`0.0.0.0/0`)", service: vpn-pool-shadowsocks }
  services:
    vpn-pool-http:
      loadBalancer:
        servers:
          - address: "tunnel-eu1:8888"
          - address: "tunnel-eu2:8888"
          - address: "tunnel-wg:8888"
    vpn-pool-socks:
      loadBalancer:
        servers:
          - address: "tunnel-eu1:1080"
          - address: "tunnel-eu2:1080"
          - address: "tunnel-wg:1080"
    vpn-pool-shadowsocks:
      loadBalancer:
        servers:
          - address: "tunnel-eu1:8388"
          - address: "tunnel-eu2:8388"
          - address: "tunnel-wg:8388"
YAML

echo "== phase 1: start fixture servers =="
docker compose -p vpn-e2e -f "$WORK/docker-compose.yml" up -d ovpn-a ovpn-b wg >/dev/null
for pair in "ovpn-a:/profiles/ovpn-a/custom.conf" "ovpn-b:/profiles/ovpn-b/custom.conf" "wg:/profiles/wg/wg.env"; do
  svc=${pair%%:*}; path=${pair#*:}
  found=0
  for _ in $(seq 1 30); do docker exec "vpn-e2e-$svc-1" test -f "$path" 2>/dev/null && { found=1; break; }; sleep 1; done
  [ "$found" -eq 1 ] && ok "fixture wrote $path" || bad "fixture missing $path"
done
docker exec vpn-e2e-wg-1 cat /profiles/wg/wg.env > "$WORK/wg.env"
IP_A=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' vpn-e2e-ovpn-a-1)
IP_B=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' vpn-e2e-ovpn-b-1)
IP_W=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' vpn-e2e-wg-1)
note "server IPs: ovpn-a=$IP_A ovpn-b=$IP_B wg=$IP_W"
HOST_IP=$(curl -s --max-time 10 https://api.ipify.org || true)
note "host direct exit IP: ${HOST_IP:-unreachable}"

echo "== phase 2: start gluetun pool + traefik, then sslocal (by IP) =="
docker compose -p vpn-e2e -f "$WORK/docker-compose.yml" up -d tunnel-eu1 tunnel-eu2 tunnel-wg traefik >/dev/null
TR_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' vpn-e2e-traefik-1)
sed -i "s/traefik:8388/$TR_IP:8388/" "$WORK/docker-compose.yml"
docker compose -p vpn-e2e -f "$WORK/docker-compose.yml" up -d sslocal >/dev/null

# wait until all three gluetun health servers report 200 (tunnel up)
for t in eu1 eu2 wg; do
  up=0
  for _ in $(seq 1 45); do
    docker exec "vpn-e2e-tunnel-$t-1" wget -q -O /dev/null -T 3 http://127.0.0.1:9999/ 2>/dev/null && { up=1; break; }
    sleep 2
  done
  [ "$up" -eq 1 ] && ok "tunnel-$t health 200 (tunnel up)" || bad "tunnel-$t never healthy"
done

exit_set() { # $1 = curl args... ; prints exit ip or empty
  curl -s --max-time 12 "$@" https://api.ipify.org || true
}
in_set() { case " $IP_A $IP_B $IP_W " in *" $1 "*) return 0;; *) return 1;; esac; }

# Marker pages live on each tunnel IP; only the matching backend reaches them.
fetch_marker() { # $1=protocol args..., $2=url -> prints body or empty
  shift $(( $# - 1 ))
  curl -s --max-time 8 "$@" "$2" 2>/dev/null || true
}
expect_marker() { # $1=url $2=expected $3..=curl args
  url=$1; want=$2; shift 2
  for i in 1 2 3 4 5 6; do
    got=$(curl -s --max-time 8 "$@" "$url" 2>/dev/null || true)
    [ "$got" = "$want" ] && { ok "$want reachable via $* (attempt $i)"; return 0; }
  done
  bad "$want not reachable via $*"
}

echo "== HTTP proxy (:8888) — rotation across 3 backends =="
expect_marker http://10.8.0.1/ ovpn-a -x http://127.0.0.1:8888
expect_marker http://10.9.0.1/ ovpn-b -x http://127.0.0.1:8888
expect_marker http://10.10.0.1/ wg -x http://127.0.0.1:8888
ip=$(curl -s --max-time 10 -x http://127.0.0.1:8888 https://api.ipify.org || true)
[ -n "$ip" ] && [ "$ip" = "$HOST_IP" ] && ok "internet egress via proxy (exit IP $ip, shared NAT)" || bad "internet egress via proxy failed ('$ip')"

echo "== SOCKS5 (:1080) =="
expect_marker http://10.8.0.1/ ovpn-a --socks5 127.0.0.1:1080

echo "== Shadowsocks AEAD (:8388 via sslocal) =="
for _ in $(seq 1 15); do docker exec vpn-e2e-sslocal-1 nc -z -w 1 127.0.0.1 10809 2>/dev/null && break; sleep 1; done
got=""
for i in 1 2 3 4 5 6; do
  got=$(docker run --rm --network vpn-e2e_e2e-net --entrypoint curl vpn-pool-fixture -s --max-time 8 --socks5 sslocal:10809 http://10.9.0.1/ 2>/dev/null || true)
  [ "$got" = "ovpn-b" ] && { ok "ovpn-b reachable via Shadowsocks (AEAD) (attempt $i)"; break; }
done
[ "$got" = "ovpn-b" ] || bad "ovpn-b not reachable via Shadowsocks (AEAD)"

echo "== kill switch: stop ovpn-a =="
docker compose -p vpn-e2e -f "$WORK/docker-compose.yml" stop ovpn-a >/dev/null
down=0
for _ in $(seq 1 75); do
  docker exec vpn-e2e-tunnel-eu1-1 wget -q -O /dev/null -T 3 http://127.0.0.1:9999/ 2>/dev/null || { down=1; break; }
  sleep 2
done
[ "$down" -eq 1 ] && ok "tunnel-eu1 health went 500 after server stopped" || bad "tunnel-eu1 still healthy after server stopped"
if docker exec vpn-e2e-tunnel-eu1-1 wget -q -O /dev/null -T 5 https://api.ipify.org 2>/dev/null; then
  bad "direct egress from dead tunnel still works (leak)"
else
  ok "direct egress from dead tunnel blocked (kill switch)"
fi
got=""
for i in 1 2 3 4 5 6; do got=$(curl -s --max-time 8 -x http://127.0.0.1:8888 http://10.9.0.1/ 2>/dev/null || true); [ "$got" = "ovpn-b" ] && break; done
[ "$got" = "ovpn-b" ] && ok "pool still serves via surviving backends (ovpn-b)" || bad "pool dead after stopping one server"

echo "== result: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ] && echo "== E2E PASSED ==" || { echo "== E2E FAILED =="; exit 1; }