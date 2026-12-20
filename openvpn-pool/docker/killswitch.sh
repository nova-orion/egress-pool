#!/bin/sh
# killswitch.sh — deny-by-default egress firewall for one OpenVPN tunnel container.
#
# Applied by entrypoint.sh before openvpn starts and re-applied on every
# openvpn restart. Rules live in the kernel netns, so they survive openvpn
# restarts and never depend on tunnel state: when the tunnel is down there is
# simply no route via tun0, and everything else is dropped.
#
# Allowed egress (IPv4):
#   - loopback
#   - established/related flows
#   - traffic routed via tun0 (the tunnel itself; only routable while up)
#   - the pre-resolved VPN server endpoints (VPN_SERVERS="ip/proto/port ...")
# Everything else — including the host route, DNS outside the tunnel, and NTP —
# is dropped. IPv6 is dropped outright (see also sysctls in entrypoint.sh).
set -eu

log() { echo "[killswitch] $*"; }

if [ -z "${VPN_SERVERS:-}" ]; then
    echo "killswitch: VPN_SERVERS is empty — refusing to start without an allow rule" >&2
    exit 1
fi

# ---- IPv4 ------------------------------------------------------------
iptables -P INPUT DROP
iptables -P OUTPUT DROP
iptables -P FORWARD DROP
iptables -F
iptables -X

# Drop DNS and NTP explicitly, everywhere (docker's embedded DNS at
# 127.0.0.11 and any host resolver are leak vectors; time sync is a
# known fingerprinting vector). These come before the lo/established
# accepts so they cannot be reached via any path.
iptables -A OUTPUT -o lo -p udp --dport 53 -j DROP
iptables -A OUTPUT -o lo -p tcp --dport 53 -j DROP
# (no --log-prefix: Alpine's iptables is the nf_tables backend, which does
# not support it; blocked packets are observable via iptables -L -v counters)
iptables -A OUTPUT -o eth0 -p udp --dport 53 -j DROP
iptables -A OUTPUT -o eth0 -p tcp --dport 53 -j DROP
iptables -A OUTPUT -o eth0 -p udp --dport 123 -j DROP

# Loopback (no DNS — dropped above)
iptables -A OUTPUT -o lo -j ACCEPT

# Return traffic for flows we initiated (incl. replies from VPN servers)
iptables -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
iptables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

# The tunnel itself. Unroutable while tun0 is down, so a dropped tunnel
# kills egress immediately instead of falling back to the host route.
iptables -A OUTPUT -o tun0 -j ACCEPT
iptables -A INPUT -i tun0 -j ACCEPT

# VPN server endpoints (pre-resolved at boot; see entrypoint.sh)
for spec in $VPN_SERVERS; do
    ip=$(echo "$spec" | cut -d/ -f1)
    proto=$(echo "$spec" | cut -d/ -f2)
    port=$(echo "$spec" | cut -d/ -f3)
    log "allow $proto -> $ip:$port"
    iptables -A OUTPUT -d "$ip" -p "$proto" --dport "$port" -j ACCEPT
done

# Inbound: proxy endpoints + status endpoint only (new connections)
iptables -A INPUT -p tcp -m multiport --dports "${PROXY_PORTS:-8888,1080,8081}" -j ACCEPT

log "ipv4 rules applied (default deny v4/v6)"

# ---- IPv6 ------------------------------------------------------------
# Fully blocked. entrypoint.sh also disables IPv6 via sysctl; these rules
# are defense in depth (e.g. if a v6 address ever appears on lo).
ip6tables -P INPUT DROP
ip6tables -P OUTPUT DROP
ip6tables -P FORWARD DROP
ip6tables -F
ip6tables -X
ip6tables -A OUTPUT -o lo -j ACCEPT
ip6tables -A INPUT -i lo -j ACCEPT
log "ipv6 rules applied (all dropped except loopback)"