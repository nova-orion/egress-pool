#!/bin/sh
# tun-up.sh — openvpn up-script (script-security 2).
# Installs the DNS servers pushed by the VPN into /etc/resolv.conf so that
# in-container name resolution goes through the tunnel only. Also marks the
# tunnel as up for the status endpoint.
touch /run/ovpn-pool/tunnel.up

: > /run/ovpn-pool/tunnel-resolv
i=1
while true; do
    opt=$(eval echo "\${foreign_option_$i:-}")
    [ -n "$opt" ] || break
    case "$opt" in
        "dhcp-option DNS "*)
            dns=$(echo "$opt" | awk '{print $3}')
            [ -n "$dns" ] && echo "nameserver $dns" >> /run/ovpn-pool/tunnel-resolv
            ;;
    esac
    i=$((i+1))
done

if [ -s /run/ovpn-pool/tunnel-resolv ]; then
    # Install tunnel DNS where the resolver actually reads (entrypoint records
    # the writable path at boot; /etc/resolv.conf is bind-mounted writable).
    RESOLV=$(cat /run/ovpn-pool/resolv-path 2>/dev/null || echo /etc/resolv.conf)
    { cat /run/ovpn-pool/tunnel-resolv; echo "options ndots:0"; } > "$RESOLV" 2>/dev/null \
        || { cat /run/ovpn-pool/tunnel-resolv; echo "options ndots:0"; } > /run/resolv.conf
fi
exit 0