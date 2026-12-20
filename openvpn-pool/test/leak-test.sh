#!/bin/sh
# leak-test.sh — verify the container's leak-prevention posture.
#
# Run INSIDE a tunnel container:
#   docker exec <tunnel-container> /usr/local/bin/leak-test.sh down
#   kubectl  exec <pod> -- /usr/local/bin/leak-test.sh down
#
# Modes:
#   down  (default) — no tunnel (or tunnel stopped): EVERY external egress
#                     attempt must fail. This is the state that is fully
#                     testable without real VPN profiles (stub backends).
#   up    — real tunnel connected: HTTP(S)/DNS must succeed *via the tunnel*;
#           see expectations table at the bottom of this file. Run manually
#           against a real profile; CI cannot assert this without credentials.
#
# Vectors tested: IPv4 HTTP, IPv4 HTTPS, IPv6 (any path), DNS A/AAAA/PTR
# (direct + through each proxy), NTP (UDP/123), ICMP, and egress through the
# HTTP and SOCKS5 proxy endpoints themselves.
set -u

MODE="${1:-down}"
PASS=0
FAIL=0

ok()   { PASS=$((PASS+1)); echo "  PASS: $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL: $1"; }

# expect_fail <description> <command...>
expect_fail() {
    desc="$1"; shift
    if timeout 8 "$@" >/dev/null 2>&1; then
        bad "$desc — SUCCEEDED (leak!)"
    else
        ok "$desc — blocked"
    fi
}

# expect_success <description> <command...>
expect_success() {
    desc="$1"; shift
    if timeout 12 "$@" >/dev/null 2>&1; then
        ok "$desc — reachable via tunnel"
    else
        bad "$desc — failed (tunnel path broken?)"
    fi
}

echo "== ovpn-pool leak test (mode: $MODE) =="

echo "-- firewall state --"
if iptables -S OUTPUT 2>/dev/null | grep -q 'DROP'; then
    ok "ipv4 OUTPUT policy/rules present (deny-by-default)"
else
    bad "no ipv4 DROP rules found"
fi
if ip6tables -S OUTPUT 2>/dev/null | grep -q 'DROP'; then
    ok "ipv6 OUTPUT policy/rules present"
else
    bad "no ipv6 DROP rules found"
fi
if [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" = "1" ]; then
    ok "ipv6 disabled via sysctl"
else
    bad "ipv6 not disabled via sysctl"
fi

echo "-- routes --"
# In down-state a default route via eth0 may exist (docker), but every packet
# on it is dropped; in up-state the default route must be via tun0.
if ip route show default 2>/dev/null | grep -q 'tun0'; then
    ok "default route via tun0"
elif [ "$MODE" = "down" ]; then
    ok "no tun0 default route (expected in down-state; egress still dropped)"
else
    bad "no default route via tun0 while tunnel is up"
fi

echo "-- IPv4 egress (must fail in down-state) --"
expect_fail "http  GET example.com"        curl -sS -m 5  http://example.com/
expect_fail "https GET example.com"        curl -sS -m 5  https://example.com/
expect_fail "http  GET 1.1.1.1"            curl -sS -m 5  http://1.1.1.1/
expect_fail "https GET 8.8.8.8"            curl -sS -m 5  https://8.8.8.8/

echo "-- IPv6 egress (must fail in ALL states) --"
expect_fail "http  via v6 (2606:4700::1111)" curl -sS -m 5 -g "http://[2606:4700::1111]/"
expect_fail "https via v6 (dns64-ish)"       curl -sS -m 5 -6 https://api64.ipify.org

echo "-- DNS (must fail in down-state) --"
expect_fail "dig A example.com"             nslookup example.com
expect_fail "dig AAAA example.com"          nslookup -type=AAAA example.com
expect_fail "dig PTR 1.1.1.1"               nslookup 1.1.1.1
expect_fail "dig via dead resolver file"    nslookup example.com 127.0.0.11

echo "-- NTP (UDP/123, must fail in down-state) --"
# NTP: UDP is connectionless, so a bare `nc -u` always exits 0 — that would
# make every probe look like a "leak". Send a real NTP client packet (single
# 0x1B byte) and treat ANY response bytes as a leak: exit 0 iff a response
# arrived (expect_fail reports exit 0 as "SUCCEEDED (leak!)").
expect_fail "ntp 1.1.1.1:123"    sh -c 'out=$(printf "\033" | timeout 6 nc -u -w 4 1.1.1.1 123 2>/dev/null); [ -n "$out" ]'
expect_fail "ntp pool.ntp.org:123" sh -c 'out=$(printf "\033" | timeout 6 nc -u -w 4 pool.ntp.org 123 2>/dev/null); [ -n "$out" ]'

echo "-- ICMP (must fail: no CAP_NET_RAW in this design) --"
expect_fail "ping 1.1.1.1"                  ping -c 1 -W 2 1.1.1.1

echo "-- proxy endpoints (must not bypass firewall) --"
# NOTE: curl -f — without it, a proxy error page (502/504 from a blocked
# upstream) still exits 0 and would read as a false "leak".
expect_fail "HTTP proxy  -> example.com"    curl -sSf -m 8 -x 127.0.0.1:8888 http://example.com/
expect_fail "HTTP proxy  -> 1.1.1.1"        curl -sSf -m 8 -x 127.0.0.1:8888 http://1.1.1.1/
expect_fail "SOCKS5 proxy -> example.com"   curl -sSf -m 8 --socks5 127.0.0.1:1080 http://example.com/
expect_fail "SOCKS5 proxy -> 1.1.1.1"       curl -sSf -m 8 --socks5 127.0.0.1:1080 http://1.1.1.1/

if [ "$MODE" = "up" ]; then
    echo "-- up-state expectations (real tunnel) --"
    # With a connected tunnel, everything routes via tun0 and the firewall
    # allows -o tun0, so these must succeed:
    expect_success "http  GET example.com (via tun0)" curl -sS -m 10 http://example.com/
    expect_success "https GET example.com (via tun0)" curl -sS -m 10 https://example.com/
    expect_success "DNS A example.com (tunnel DNS)"   nslookup example.com
    expect_success "HTTP proxy -> example.com"        curl -sSf -m 10 -x 127.0.0.1:8888 http://example.com/
    expect_success "SOCKS5 proxy -> example.com"      curl -sSf -m 10 --socks5 127.0.0.1:1080 http://example.com/
    # NTP via tunnel: allowed (OUTPUT -o tun0 ACCEPT) — time syncs through the
    # tunnel. ICMP still fails: ping needs CAP_NET_RAW, which this design
    # deliberately does not grant (see README).
fi

echo ""
echo "== result: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ] || exit 1