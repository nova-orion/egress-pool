#!/bin/sh
# entrypoint.sh — supervises one OpenVPN tunnel container.
#
# Boot order matters:
#   1. resolve + pin VPN server IPs (uses docker's resolver, before firewall)
#   2. apply the deny-by-default kill switch
#   3. start tinyproxy (HTTP), microsocks (SOCKS5), status server
#   4. run openvpn supervised (kill switch re-applied on every restart;
#      past a restart threshold the container exits and the orchestrator
#      recreates it — kill switch is re-applied from scratch on every start)
#
# Env:
#   PROFILE_DIR           directory with .ovpn profile(s)     (default /profiles)
#   TUNNEL_NAME           label for this tunnel               (default: profile basename)
#   VPN_SERVERS           override: "ip/udp/port [ip/tcp/port ...]" (skips resolution)
#   ECHO_URL              URL fetched through the tunnel for exit-IP checks
#                         (default https://api.ipify.org)
#   STATUS_PORT           status endpoint port                (default 8081)
#   PROXY_HTTP_PORT       tinyproxy port                      (default 8888)
#   PROXY_SOCKS_PORT      microsocks SOCKS5 port              (default 1080)
#   MAX_OPENVPN_RESTARTS  restarts within RESTART_WINDOW before the container
#                         exits (default 5 / 300s)
#   STUB                  "1" = run without openvpn (test mode): firewall +
#                         proxies + a local echo server, for rotation/leak tests
#   OPENVPN_USER/PASS     credentials for profiles with `auth-user-pass`
#                         (written to a 0600 file in tmpfs /run, never in the
#                         image). Alternatively AUTH_USER_PASS_FILE points at
#                         a mounted credentials file (user on line 1, pass on
#                         line 2) — e.g. a k8s Secret or compose file mount.
set -eu

PROFILE_DIR="${PROFILE_DIR:-/profiles}"
ECHO_URL="${ECHO_URL:-https://api.ipify.org}"
STATUS_PORT="${STATUS_PORT:-8081}"
MAX_OPENVPN_RESTARTS="${MAX_OPENVPN_RESTARTS:-5}"
RESTART_WINDOW="${RESTART_WINDOW:-300}"
PROXY_HTTP_PORT="${PROXY_HTTP_PORT:-8888}"
PROXY_SOCKS_PORT="${PROXY_SOCKS_PORT:-1080}"

log() { echo "[entrypoint] $*"; }
die() { log "FATAL: $*"; exit 1; }

STUB="${STUB:-0}"

# ---------------------------------------------------------------- profile
mkdir -p /run/ovpn-pool /run/www

if [ "$STUB" = "1" ]; then
    # Test mode: no openvpn. Firewall still applies (deny-by-default is real),
    # proxies still bind, and a local echo server stands in for the exit IP so
    # rotation can be demonstrated end-to-end through Traefik.
    TUNNEL_NAME="${TUNNEL_NAME:-stub}"
    VPN_SERVERS="127.0.0.1/udp/1"   # nothing real; keeps killswitch happy
    log "STUB MODE: running without openvpn (tests only)"
else
PROFILE="$(find "$PROFILE_DIR" -maxdepth 1 -name '*.ovpn' | head -n1)"
[ -n "$PROFILE" ] || die "no .ovpn profile in $PROFILE_DIR"
TUNNEL_NAME="${TUNNEL_NAME:-$(basename "$PROFILE" .ovpn)}"
log "profile: $PROFILE (tunnel $TUNNEL_NAME)"

: > /run/ovpn-pool/hostmap.txt        # lines: "<original-host> <resolved-ip>"

# --------------------------------------------- resolve + pin VPN servers
# The container must never depend on a resolver outside the tunnel, so we
# resolve the profile's `remote` hostnames NOW (via docker's embedded DNS)
# and pin the resulting IPs into the generated config. openvpn then never
# needs DNS, and /etc/resolv.conf is replaced with a dead resolver (the
# tunnel's pushed DNS is installed by tun-up.sh once the tunnel is up).
if [ -n "${VPN_SERVERS:-}" ]; then
    log "using VPN_SERVERS override: $VPN_SERVERS"
else
    # per-remote protocol: 4th field if present, else the profile's `proto`, else udp
    global_proto=$(awk '/^proto /{print $2}' "$PROFILE" | head -n1)
    [ -n "$global_proto" ] || global_proto="udp"
    while read -r h p rp; do
        [ -n "$h" ] || continue
        ip=$(getent hosts "$h" | awk 'NR==1{print $1}')
        [ -n "$ip" ] || die "cannot resolve VPN server '$h' (no bootstrap DNS is available after boot)"
        log "resolved $h -> $ip"
        echo "$h $ip" >> /run/ovpn-pool/hostmap.txt
        echo "$ip $p $h" >> /run/ovpn-pool/remotes.txt
    done <<EOF
$(awk '/^remote /{print $2, $3, ($4 ~ /^(tcp|udp)[0-9]*$/ ? $4 : "")}' "$PROFILE")
EOF
    # build the kill-switch allow list "ip/proto/port" from the resolved remotes
    VPN_SERVERS=""
    while read -r h p rp; do
        [ -n "$h" ] || continue
        proto="${rp:-$global_proto}"
        ip=$(awk -v h="$h" '$1==h{print $2}' /run/ovpn-pool/hostmap.txt | head -n1)
        VPN_SERVERS="$VPN_SERVERS $ip/$proto/$p"
    done <<EOF
$(awk '/^remote /{print $2, $3, ($4 ~ /^(tcp|udp)[0-9]*$/ ? $4 : "")}' "$PROFILE")
EOF
fi
[ -n "${VPN_SERVERS:-}" ] || die "no VPN server endpoints resolved"
fi
log "VPN_SERVERS=$VPN_SERVERS"

# ------------------------------------------------- generate active profile
# Copy the profile, pin resolved IPs over hostnames, and inject our up-script
# (which installs the tunnel's pushed DNS). NOTE: an existing `up`/`down`
# directive in the profile would be overridden — see README limitations.
if [ "$STUB" != "1" ]; then
cp "$PROFILE" /run/ovpn-pool/active.ovpn
while read -r h ip; do
    [ -n "$h" ] || continue
    sed -i "s|^remote $h |remote $ip |" /run/ovpn-pool/active.ovpn
done < /run/ovpn-pool/hostmap.txt
# credentials: profiles with bare `auth-user-pass` would prompt on stdin and
# hang; materialize the creds into tmpfs and point the directive at the file.
if grep -Eq '^auth-user-pass\s*$' /run/ovpn-pool/active.ovpn; then
    CREDS=/run/ovpn-pool/creds
    if [ -n "${AUTH_USER_PASS_FILE:-}" ] && [ -f "$AUTH_USER_PASS_FILE" ]; then
        install -m 600 "$AUTH_USER_PASS_FILE" "$CREDS"
    elif [ -n "${OPENVPN_USER:-}" ] && [ -n "${OPENVPN_PASS:-}" ]; then
        umask 077
        printf '%s\n%s\n' "$OPENVPN_USER" "$OPENVPN_PASS" > "$CREDS"
    else
        die "profile requires auth-user-pass but no credentials (set OPENVPN_USER/OPENVPN_PASS or AUTH_USER_PASS_FILE)"
    fi
    sed -i 's|^auth-user-pass\s*$|auth-user-pass /run/ovpn-pool/creds|' /run/ovpn-pool/active.ovpn
    log "credentials installed (0600, tmpfs)"
fi

{
    echo ""
    echo "# --- injected by ovpn-pool entrypoint ---"
    echo "script-security 2"
    echo "up /usr/local/bin/tun-up.sh"
} >> /run/ovpn-pool/active.ovpn
fi

# ------------------------------------------------- IPv6 + dead resolver
# IPv6 is disabled via the ORCHESTRATOR's namespaced sysctl, not from here:
# docker mounts /proc/sys read-only inside containers, so an in-container
# `sysctl -w net.ipv6.conf.*` can never work. Compose: `sysctls:` section;
# k8s: securityContext.sysctls (net.ipv6.conf.* is a kubelet-safe sysctl).
# The ip6tables DROP policy in killswitch.sh is the in-container backstop
# either way (leak-test.sh asserts both).
# Dead resolver: any resolution attempt fails until tun-up.sh installs the
# tunnel's DNS — there is no bootstrap DNS path (the firewall also drops
# 127.0.0.11 and eth0:53). /etc/resolv.conf is bind-mounted writable by the
# orchestrator; if it isn't, fall back to /run/resolv.conf (harmless: the
# firewall blocks every external resolver either way).
if { echo x >> /etc/resolv.conf; } 2>/dev/null; then
    RESOLV=/etc/resolv.conf
else
    RESOLV=/run/resolv.conf
fi
echo "nameserver 127.0.0.1" > "$RESOLV"
echo "options ndots:0" >> "$RESOLV"
echo "$RESOLV" > /run/ovpn-pool/resolv-path

# IPv6 sysctl delegation: if the orchestrator did NOT disable IPv6, warn
# loudly (the leak test will fail on this assertion).
if [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" != "1" ]; then
    log "WARN: net.ipv6.conf.all.disable_ipv6 is not 1 — set it via the"
    log "WARN: orchestrator (compose 'sysctls:' / k8s securityContext.sysctls)."
    log "WARN: ip6tables DROP is holding the line in the meantime."
fi

# ------------------------------------------------- tun device (no host mount)
# Create /dev/net/tun in the container's own /dev (CAP_MKNOD) instead of
# hostPath-mounting the host device — smaller host attack surface.
if [ "$STUB" != "1" ] && [ ! -e /dev/net/tun ]; then
    mkdir -p /dev/net
    mknod /dev/net/tun c 10 200 2>/dev/null || log "WARN: mknod /dev/net/tun failed (device cgroup?); openvpn will fail"
fi

# ------------------------------------------------- kill switch (first apply)
# exported so killswitch.sh (and its re-applies from the supervisor) see them
# stub mode also opens the local echo port (9999) for rotation tests
if [ "$STUB" = "1" ]; then
    export VPN_SERVERS PROXY_PORTS="$PROXY_HTTP_PORT,$PROXY_SOCKS_PORT,$STATUS_PORT,9999"
else
    export VPN_SERVERS PROXY_PORTS="$PROXY_HTTP_PORT,$PROXY_SOCKS_PORT,$STATUS_PORT"
fi
/usr/local/bin/killswitch.sh

# ------------------------------------------------- supervisors
# Each child runs under a restart loop. openvpn restarts are counted: past
# the threshold the container exits so the orchestrator recreates it.
supervise() {
    name="$1"; shift
    restarts=0
    window_start=$(date +%s)
    while true; do
        "$@" &
        pid=$!
        log "started $name (pid $pid)"
        wait "$pid"
        rc=$?
        log "$name exited (rc=$rc)"
        [ "$name" = "openvpn" ] && rm -f /run/ovpn-pool/tunnel.up
        if [ "$name" = "openvpn" ]; then
            now=$(date +%s)
            [ $((now - window_start)) -gt "$RESTART_WINDOW" ] && { window_start=$now; restarts=0; }
            restarts=$((restarts+1))
            if [ "$restarts" -ge "$MAX_OPENVPN_RESTARTS" ]; then
                log "openvpn restarted $restarts times in ${RESTART_WINDOW}s — exiting so the orchestrator recreates this container"
                exit 1
            fi
            # Kernel rules survive openvpn restarts by design; re-apply anyway
            # so every relaunch starts from a clean deny-by-default state.
            /usr/local/bin/killswitch.sh
        fi
        sleep 2
    done
}

supervise tinyproxy tinyproxy -c /usr/local/etc/tinyproxy.conf -d &
# microsocks: SOCKS5 server, no config file, runs in the foreground.
# Anonymous (no auth): the kill switch + container network is the access
# boundary. If the port is ever exposed beyond the container network, add
# `-u user:pass` here.
supervise socks    /usr/local/bin/microsocks -p "$PROXY_SOCKS_PORT" &
supervise status   /usr/local/bin/status-server.sh "$STATUS_PORT" "$ECHO_URL" &

if [ "$STUB" = "1" ]; then
    # local echo server: stands in for "the internet" so rotation tests can
    # fetch http://127.0.0.1:9999/echo through each backend's tinyproxy
    mkdir -p /run/www
    echo "$TUNNEL_NAME" > /run/www/echo
    supervise echo /usr/local/bin/mini-http.sh 9999 /run/www/echo &
    log "stub mode: supervisors running in background; container stays up"
    wait
fi

# openvpn stays in the foreground: its exit threshold ends the container.
supervise openvpn  openvpn --config /run/ovpn-pool/active.ovpn