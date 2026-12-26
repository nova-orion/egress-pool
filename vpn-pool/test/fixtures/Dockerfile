# E2E fixture: local VPN servers (OpenVPN / WireGuard) that stand in for
# a real provider, plus dnsmasq on the tunnel address and sslocal for the
# Shadowsocks leg. One container per server; profiles are written to the
# shared `profiles` volume for Gluetun to mount.
FROM alpine:3.22
RUN apk add --no-cache openvpn wireguard-tools dnsmasq openssl iptables \
      iproute2 curl wget bash xz socat
# sslocal (shadowsocks-rust) for the Shadowsocks leg test
ADD https://github.com/shadowsocks/shadowsocks-rust/releases/download/v1.24.0/shadowsocks-v1.24.0.x86_64-unknown-linux-musl.tar.xz /tmp/ss.tar.xz
RUN tar -xJf /tmp/ss.tar.xz -C /usr/local/bin sslocal && rm /tmp/ss.tar.xz
COPY server-entry.sh /usr/local/bin/server-entry.sh
RUN chmod +x /usr/local/bin/server-entry.sh
ENTRYPOINT ["/usr/local/bin/server-entry.sh"]