# ovpn-pool tunnel container — one OpenVPN profile + HTTP/SOCKS5 proxy endpoints.
#
# Base: Alpine (small, security-tracked). Runtime packages are Alpine-repo
# maintained: openvpn, tinyproxy, iptables/ip6tables. The SOCKS5 server
# (microsocks) is built from a pinned upstream tag in the builder stage —
# Alpine's dante-server 1.4.4 drops connections during the SOCKS5 handshake
# in this runtime (its negotiate-child exits before replying), so dante is
# not used.
#
# Runs as root because tun creation + iptables require it; containment comes
# from: cap_drop ALL + only NET_ADMIN/MKNOD added back, no-new-privileges,
# read-only rootfs with tmpfs for /run and /tmp, and no host mounts beyond
# the read-only profile dir. All processes (openvpn, tinyproxy, microsocks)
# run as root in-container: cap_drop ALL removes CAP_SETUID/SETGID, so
# in-container uid dropping is impossible without re-adding those caps — the
# capability set + netns isolation is the boundary instead (see README).
############################################################################

# ---------------------------------------------------------------- builder ---
# microsocks: tiny multithreaded SOCKS5 server (single C file, no config
# parsing, no auth by default — the firewall/container network is the access
# boundary). Pin: bump ARG and re-review upstream diffs on each bump.
# todo version https://hub.docker.com/v2/repositories/library/alpine/tags (keep both FROM lines in sync)
FROM alpine:3.22 AS builder

# todo version https://github.com/rofl0r/microsocks/tags
ARG MICROSOCKS_VERSION=1.0.5

RUN apk add --no-cache gcc make git musl-dev \
    && git clone --depth 1 --branch "v${MICROSOCKS_VERSION}" \
        https://github.com/rofl0r/microsocks /src \
    && make -C /src microsocks

# ---------------------------------------------------------------- runtime ---
# todo version https://hub.docker.com/v2/repositories/library/alpine/tags (keep both FROM lines in sync)
FROM alpine:3.22

RUN apk add --no-cache \
        openvpn \
        tinyproxy \
        iptables \
        ip6tables \
        curl \
        bind-tools \
        iproute2 \
    && mkdir -p /profiles /run/ovpn-pool /run/www /usr/local/etc

COPY --from=builder /src/microsocks /usr/local/bin/microsocks
# NOTE: /etc/resolv.conf must be bind-mounted writable by the orchestrator
# (compose: host file; k8s: emptyDir+subPath) — docker/k8s keep it read-only
# under a read-only rootfs, and the entrypoint/tun-up.sh manage resolver
# contents (dead resolver at boot, tunnel DNS on connect). See README "DNS".

COPY docker/entrypoint.sh    /usr/local/bin/entrypoint.sh
COPY docker/killswitch.sh    /usr/local/bin/killswitch.sh
COPY docker/tun-up.sh        /usr/local/bin/tun-up.sh
COPY docker/status-server.sh /usr/local/bin/status-server.sh
COPY docker/mini-http.sh     /usr/local/bin/mini-http.sh
COPY test/leak-test.sh       /usr/local/bin/leak-test.sh
COPY docker/tinyproxy.conf   /usr/local/etc/tinyproxy.conf

RUN chmod +x /usr/local/bin/*.sh /usr/local/bin/microsocks

# volatile dirs are tmpfs-mounted by the orchestrator (compose/k8s):
#   /run  (openvpn state, generated config, status files, resolv.conf)
# Capabilities (set by orchestrator, not here): NET_ADMIN + MKNOD only.
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]