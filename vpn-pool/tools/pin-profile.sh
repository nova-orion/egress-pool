#!/bin/sh
# pin-profile.sh <input.ovpn> <output.ovpn>
#
# Gluetun's firewall blocks initial DNS, so a custom OpenVPN config must
# name the VPN server by IP. This resolves the FIRST `remote` hostname to
# its first A record and rewrites only that line (Gluetun uses only the
# first remote anyway). Idempotent: an IP remote is copied verbatim.
set -eu

[ $# -eq 2 ] || { echo "usage: $0 <input.ovpn> <output.ovpn>" >&2; exit 2; }
[ -f "$1" ] || { echo "no such file: $1" >&2; exit 1; }

awk '
  !done && /^remote[[:space:]]/ {
    done = 1
    host = $2
    if (host !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {
      cmd = "getent ahostsv4 " host " | awk '\''NR==1{print $1}'\''"
      cmd | getline ip
      close(cmd)
      if (ip == "") { print "cannot resolve " host > "/dev/stderr"; exit 2 }
      printf "remote %s %s\n", ip, $3
      next
    }
  }
  { print }
' "$1" > "$2"

echo "pinned: $(grep -m1 '^remote ' "$2")"