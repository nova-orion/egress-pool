Put exactly ONE .ovpn profile per tunnel directory:

  profiles/eu1/<provider>.ovpn   -> service tunnel-eu1
  profiles/eu2/<provider>.ovpn   -> service tunnel-eu2

The entrypoint picks the first *.ovpn found in the container's /profiles
(mounted from the matching directory), so one file per directory keeps the
mapping deterministic. Add a tunnel = new profiles/<name>/ dir + a
tunnel-<name> service block in docker-compose.yml + a backend line in
traefik/dynamic/ovpn-pool.yml (both :8888 and :1080 lists).

Profiles with a bare `auth-user-pass` take credentials from OPENVPN_USER /
OPENVPN_PASS (.env) or AUTH_USER_PASS_FILE (mounted user\npass file).