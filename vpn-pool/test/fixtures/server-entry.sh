#!/bin/bash
# Fixture VPN server. Env: KIND=ovpn|wg, NET=10.8.0.0/24, TUNNEL_IP=10.8.0.1,
# PORT=1194, OUT=/profiles/ovpn-a (shared volume).
set -eu
mkdir -p "$OUT"
cd "$OUT"
IP=$(hostname -i | awk '{print $1}')
PREFIX=$(echo "$NET" | grep -o '/[0-9]*' | tr -d '/')
# netmask from prefix length (no python in the fixture image)
m=0; for ((i=0; i<PREFIX; i++)); do m=$(( (m << 1) | 1 )); done; m=$(( m << (32 - PREFIX) ))
NETMASK="$(( (m >> 24) & 255 ))$(( (m >> 16) & 255 )).$(( (m >> 8) & 255 ))$(( m & 255 ))"
NETMASK=$(printf '%d.%d.%d.%d' "$(( (m >> 24) & 255 ))" "$(( (m >> 16) & 255 ))" "$(( (m >> 8) & 255 ))" "$(( m & 255 ))" )
NETADDR=$(echo "$NET" | cut -d/ -f1)
CLIENT_IP=$(echo "$TUNNEL_IP" | awk -F. '{print $1"."$2"."$3".2"}')

# per-server marker page on the tunnel IP: only the matching Gluetun
# backend can reach it (Gluetun's firewall blocks other backends' egress)
start_marker() {
  # busybox httpd is not in this image; serve the marker with socat
  local name; name=$(basename "$OUT")
  printf '#!/bin/sh\nprintf "HTTP/1.1 200 OK\\r\\nContent-Length: %s\\r\\n\\r\\n%s\\n" %s %s\n' "${#name}" "$name" "$name" > /usr/local/bin/marker.sh
  chmod +x /usr/local/bin/marker.sh
  socat TCP-LISTEN:80,reuseaddr,fork SYSTEM:/usr/local/bin/marker.sh &
}

gen_dns() {  # $1 = tunnel server IP
  printf 'interface=tun0\nbind-interfaces\nlisten-address=%s\nserver=1.1.1.1\n' "$1" > /etc/dnsmasq.conf
}

start_dns() {
  for _ in $(seq 1 20); do ip addr show tun0 2>/dev/null | grep -q "$1" && break; sleep 1; done
  dnsmasq --conf-file=/etc/dnsmasq.conf &
}

if [ "$KIND" = ovpn ]; then
  if [ ! -f custom.conf ]; then
    openssl dhparam -out dh2048.pem 2048 2>/dev/null; chmod 644 dh2048.pem
    openssl req -x509 -newkey rsa:2048 -keyout ca.key -out ca.crt -days 2 -nodes \
      -subj "/CN=test-ca" 2>/dev/null
    for n in server client; do
      openssl req -newkey rsa:2048 -keyout $n.key -out $n.csr -nodes -subj "/CN=$n" 2>/dev/null
      openssl x509 -req -in $n.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
        -out $n.crt -days 2 2>/dev/null
    done
    openvpn --genkey secret ta.key; chmod 644 ta.key
    printf '#!/bin/sh\nexit 0\n' > verify.sh; chmod +x verify.sh
    printf '#!/bin/sh\niptables -t nat -A POSTROUTING -s %s -o eth0 -j MASQUERADE\niptables -A FORWARD -i tun0 -o eth0 -j ACCEPT\niptables -A FORWARD -i eth0 -o tun0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT\n' "$NET" > up.sh
    printf '#!/bin/sh\niptables -t nat -D POSTROUTING -s %s -o eth0 -j MASQUERADE\niptables -D FORWARD -i tun0 -o eth0 -j ACCEPT\niptables -D FORWARD -i eth0 -o tun0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT\n' "$NET" > down.sh
    chmod +x up.sh down.sh
    cat > server.conf <<EOF
script-security 2
port $PORT
proto udp
dev tun
topology subnet
server $NETADDR $NETMASK
dh dh2048.pem
ecdh-curve prime256v1
ca $OUT/ca.crt
cert $OUT/server.crt
key $OUT/server.key
tls-auth $OUT/ta.key 0
cipher AES-256-GCM
auth SHA256
verify-client-cert none
auth-user-pass-verify $OUT/verify.sh via-env
push "redirect-gateway def1"
push "dhcp-option DNS $TUNNEL_IP"
up $OUT/up.sh
down $OUT/down.sh
user nobody
group nogroup
persist-tun
status /tmp/openvpn-status.log
verb 3
EOF
    inline() { echo "<$1>"; cat "$2"; echo "</$1>"; }
    {
      echo "client"; echo "dev tun"; echo "proto udp"
      echo "remote $IP $PORT"
      echo "nobind"; echo "redirect-gateway def1"
      echo "cipher AES-256-GCM"; echo "auth SHA256"; echo "ecdh-curve prime256v1"
      echo "verb 3"; echo "fast-io"
      inline ca ca.crt; inline cert client.crt; inline key client.key
      inline tls-auth ta.key; echo "key-direction 1"
    } > custom.conf
  fi
  gen_dns "$TUNNEL_IP"
  openvpn --config server.conf &
  start_dns "$TUNNEL_IP"
  start_marker
  wait

elif [ "$KIND" = wg ]; then
  if [ ! -f wg.env ]; then
    wg genkey > server.key; wg pubkey < server.key > server.pub
    wg genkey > client.key; wg pubkey < client.key > client.pub
    cat > wg0.conf <<EOF
[Interface]
PrivateKey = $(cat server.key)
Address = $TUNNEL_IP/$PREFIX
ListenPort = $PORT
PostUp = iptables -t nat -A POSTROUTING -s $NET -o eth0 -j MASQUERADE; iptables -A FORWARD -i wg0 -o eth0 -j ACCEPT; iptables -A FORWARD -i eth0 -o wg0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
PostDown = iptables -t nat -D POSTROUTING -s $NET -o eth0 -j MASQUERADE; iptables -D FORWARD -i wg0 -o eth0 -j ACCEPT; iptables -D FORWARD -i eth0 -o wg0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT

[Peer]
PublicKey = $(cat client.pub)
AllowedIPs = $CLIENT_IP/32
EOF
    {
      echo "WIREGUARD_ENDPOINT_IP=$IP"
      echo "WIREGUARD_ENDPOINT_PORT=$PORT"
      echo "WIREGUARD_PUBLIC_KEY=$(cat server.pub)"
      echo "WIREGUARD_PRIVATE_KEY=$(cat client.key)"
      echo "WIREGUARD_ADDRESSES=$CLIENT_IP/32"
    } > wg.env
  fi
  # net.ipv4.ip_forward=1 must come from the orchestrator (sysctls:)
  gen_dns "$TUNNEL_IP"
  wg-quick up "$OUT/wg0.conf"
  start_dns "$TUNNEL_IP"
  start_marker
  sleep infinity &
  wait
fi