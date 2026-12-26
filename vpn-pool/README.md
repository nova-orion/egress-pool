# vpn-pool

A pool of VPN exit IPs fronted by Traefik, built on **Gluetun**
(<https://github.com/passteque/gluetun>, image `qmcgaw/gluetun`).

One Gluetun container per tunnel profile. Gluetun does everything else:
the VPN client, kill-switch firewall, DNS-through-tunnel, auto-restart,
and its own built-in HTTP (`:8888`) and SOCKS5 (`:1080`) proxies.
Traefik TCP routers round-robin across the backends. This repo contains
**no VPN code** — just Gluetun config, Traefik wiring, and Kustomize
packaging.

```
client (HTTP/SOCKS5) ─▶ Traefik TCP :8888 / :1080
                              │
                 ┌────────────┼────────────┐
                 ▼            ▼            ▼
            Gluetun A    Gluetun B    Gluetun C
            custom.conf  custom.conf  custom.conf
            proxy+fw     proxy+fw     proxy+fw
                 │            │            │
                 ▼            ▼            ▼
              exit IP      exit IP      exit IP
```

## Layout

```
docker-compose.yml      # Traefik + 2 Gluetun tunnels (hand-written sample)
.env.example            # OPENVPN_USER / OPENVPN_PASSWORD
tools/pin-profile.sh    # resolve first `remote` hostname -> IP (Gluetun needs IPs)
profiles/               # one IP-pinned custom.conf per tunnel (placeholders)
traefik/dynamic/vpn-pool.yml   # TCP router config for the compose Traefik
k8s/                    # self-contained Kustomize config — see k8s/README.md
test/smoke-test.sh      # Gluetun + Traefik start-up smoke test (no creds needed)
test/e2e.sh             # full E2E vs local OpenVPN + WireGuard fixtures
test/fixtures/          # fixture VPN servers (OpenVPN/WireGuard + dnsmasq + sslocal)
examples/nodejs/proxy-client.mjs  # per-request fetch/axios proxy agents
```

## Quick start (Docker Compose)

```sh
cp .env.example .env          # set OPENVPN_USER / OPENVPN_PASSWORD
./tools/pin-profile.sh <your>.ovpn profiles/eu1/custom.conf
./tools/pin-profile.sh <your>.ovpn profiles/eu2/custom.conf
docker compose up -d
curl -x http://127.0.0.1:8888 https://api.ipify.org    # HTTP, exit IP rotates
curl --socks5 127.0.0.1:1080 https://api.ipify.org    # SOCKS5
```

Gluetun runs exactly as its docs prescribe (custom provider):

```yaml
  tunnel-eu1:
    image: qmcgaw/gluetun:latest  # SOCKS5 was re-added on master (PR #3336,
                                  # 2026-05-21) and is not in any release yet
    cap_drop: [ALL]
    # CHOWN/SETPCAP/SETUID/SETGID: Gluetun/OpenVPN chown + privilege-drop at
    # startup; NET_RAW: Gluetun ICMP health checks
    cap_add: [NET_ADMIN, CHOWN, CAP_SETPCAP, CAP_SETUID, CAP_SETGID, NET_RAW]
    devices: [/dev/net/tun:/dev/net/tun]
    environment:
      VPN_SERVICE_PROVIDER: custom
      VPN_TYPE: openvpn
      OPENVPN_CUSTOM_CONFIG: /gluetun/custom.conf
      OPENVPN_USER: ${OPENVPN_USER}
      OPENVPN_PASSWORD: ${OPENVPN_PASSWORD}
      HTTPPROXY: on
      SOCKS5_ENABLED: on
      HEALTH_SERVER_ADDRESS: 0.0.0.0:9999
    volumes:
      - ./profiles/eu1/custom.conf:/gluetun/custom.conf:ro
```

Notes (all from the Gluetun docs):

- **IP-pinned profiles**: Gluetun's firewall blocks initial DNS, so the
  first `remote` must be an IP — `tools/pin-profile.sh` does that. Only
  the first `remote` is used; relative paths (`ca ca.crt`) don't work —
  use absolute `/gluetun/...` paths.
- **Post-quantum Surfshark WireGuard is NOT supported** — Gluetun speaks
  stock WireGuard/OpenVPN only (see report). Classic Surfshark WireGuard
  works via the built-in `VPN_SERVICE_PROVIDER=surfshark` preset instead.
- **Traefik**: OSS has no SOCKS5 entrypoint; both protocols are TCP
  routers (byte-transparent). TCP services use `address:`, not `url:`.
  No Traefik `healthCheck` — Gluetun's health server (`:9999`, 200 up /
  500 down) + its auto-restart are the liveness layer.
- **Gluetun's rootfs stays writable** (it writes `/etc/openvpn/target.ovpn`
  at runtime); caps are still drop-ALL + `NET_ADMIN` only.

## Kubernetes

Self-contained Kustomize config in `k8s/` — see
[`k8s/README.md`](k8s/README.md). One Gluetun Deployment per tunnel
instance, profile Secrets, creds via `envs:` secretGenerator, health
probes on `:9999`.

## Node.js consumers

Per-request proxy agents: `examples/nodejs/proxy-client.mjs` (undici
`ProxyAgent`, axios `proxy`, `socks-proxy-agent`).

## Testing

```sh
./test/e2e.sh               # full end-to-end: local OpenVPN + WireGuard
                            # fixtures -> Traefik -> all 3 proxies, rotation,
                            # internet egress, kill switch (15 assertions)
./test/smoke-test.sh        # start-up only, placeholder profiles (tunnels down)
kubectl kustomize k8s/apps/overlay/vpn-pool   # needs a `creds` file present
```

CI (`.github/workflows/ci.yml`) runs smoke + E2E + kustomize on every
push. No image is built — Gluetun's upstream image is used as-is. The E2E
needs no provider credentials: fixture servers stand in for a provider.

### E2E findings (verified against the official docs)

- **SOCKS5 only exists on `:latest`** — re-added on master (PR #3336),
  absent from every release tag (latest v3.41.3 has no SOCKS5 at all).
  That's why the pool uses `:latest`, not a release tag.
- **Caps beyond `NET_ADMIN`**: `CHOWN` (Gluetun chowns its generated
  config), `CAP_SETPCAP`/`CAP_SETUID`/`CAP_SETGID` (OpenVPN privilege
  drop), `NET_RAW` (Gluetun ICMP health checks) — all confirmed from
  Gluetun/OpenVPN logs, not guessed.

## Known limitations

- Custom-provider profiles are OpenVPN only in this layout; WireGuard
  needs `VPN_TYPE=wireguard` + `WIREGUARD_*` envs (provider preset or
  custom — Gluetun docs).
- The shipped `profiles/*/custom.conf` and `k8s/.../instances/*/custom.conf`
  are sanitized placeholders — replace with pinned real profiles before
  deploying.
- Gluetun's proxy auth is off by default (`HTTPPROXY_USER`/`SOCKS5_USER`
  unset) — the trust boundary is the container network / k8s NetworkPolicy,
  never expose the proxy ports beyond it.