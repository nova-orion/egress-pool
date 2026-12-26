Put exactly ONE IP-pinned .ovpn profile per tunnel directory:

  profiles/eu1/custom.conf   -> service tunnel-eu1
  profiles/eu2/custom.conf   -> service tunnel-eu2

Make a profile from a real provider .ovpn with tools/pin-profile.sh —
Gluetun's firewall blocks initial DNS, so `remote` must be an IP, and
Gluetun only uses the FIRST `remote` line. Relative file references
(ca.crt, up.sh, ...) don't work in Gluetun: use absolute /gluetun/ paths.
The shipped custom.conf files are sanitized placeholders.