# openvpn-pool

Self-contained proxy-pool service: **one container per OpenVPN `.ovpn`
profile**, each running openvpn + an HTTP CONNECT proxy (tinyproxy) + a SOCKS5
proxy (microsocks) behind a deny-by-default kill switch, fronted by Traefik
TCP routers that round-robin across every tunnel's exit IP.

Deployable on Docker Compose and Kubernetes (Kustomize config in `k8s/`).
Credentials are never baked into the image.

```
                        ┌────────────────────────────────────────────┐
 client (HTTP/SOCKS5) ─▶│ Traefik  :8888 httpproxy / :1080 socks     │
                        │ TCP routers, round-robin (default wrr)     │
                        └───────┬───────────────┬────────────────────┘
                                │               │
                   ┌────────────▼──┐       ┌────▼────────────┐
                   │ tunnel-eu1    │       │ tunnel-au1      │   ... one per profile
                   │ tinyproxy 8888│       │ tinyproxy 8888  │
                   │ microsocks1080│       │ microsocks 1080 │
                   │ openvpn tun0  │       │ openvpn tun0    │
                   │ iptables kill │       │ iptables kill   │
                   └───────┬───────┘       └────┬────────────┘
                           ▼                    ▼
                     VPN exit              VPN exit
```

Every container enforces the same posture: `cap_drop: ALL` (+ only
`NET_ADMIN`/`MKNOD` added back), no-new-privileges, read-only rootfs, tmpfs
`/run` + `/tmp`, IPv6 disabled via orchestrator sysctls, and an iptables
kill switch applied **before any daemon starts** and re-applied on every
openvpn restart. Past a restart threshold the container exits so the
orchestrator recreates it from a clean deny-by-default state.

## Layout

```
Dockerfile               # alpine 3.22 runtime + microsocks builder stage
docker-compose.yml       # hand-written sample: Traefik + 2 tunnel services
.env.example             # OPENVPN_USER/OPENVPN_PASS template
profiles/                # drop one .ovpn per tunnel dir (see profiles/README.txt)
resolv/                  # per-tunnel placeholder resolv.conf host files (writable mounts)
docker/
  entrypoint.sh          # boot order, profile pinning, supervisors, restart policy
  killswitch.sh          # deny-by-default iptables/ip6tables (v4+v6)
  tun-up.sh              # openvpn up-script: tunnel DNS, marker file
  status-server.sh       # /status.json exit-IP health endpoint
  mini-http.sh           # tiny nc-based file server (status + stub echo)
  tinyproxy.conf         # HTTP CONNECT proxy config
traefik/dynamic/ovpn-pool.yml   # TCP router config template (compose flavor)
k8s/                     # self-contained Kustomize config — see k8s/README.md
test/
  smoke-test.sh          # builds image, stub pool + traefik, rotation/SOCKS/leak tests
  leak-test.sh           # runs inside a container: asserts every leak vector is closed
examples/nodejs/proxy-client.mjs  # per-request fetch/axios proxy agents
```

## Quick start (Docker Compose)

A hand-written sample lives at **`docker-compose.yml`** (Traefik + 2 tunnel
services). Supporting pieces:

- `profiles/<tunnel>/` — exactly one `.ovpn` per tunnel directory (see
  `profiles/README.txt`)
- `resolv/<tunnel>.conf` — placeholder host files, bind-mounted **writable**
  at `/etc/resolv.conf`, one per tunnel (see "DNS" below)
- `.env` — copy from `.env.example`, set `OPENVPN_USER`/`OPENVPN_PASS`
  (or mount an `auth-user-pass` file and set `AUTH_USER_PASS_FILE`)

```sh
docker build -t ovpn-pool:latest .
docker compose up -d
# use the pool:
curl -x http://127.0.0.1:8888 https://api.ipify.org     # HTTP  (exit IP, rotates)
curl --socks5 127.0.0.1:1080 https://api.ipify.org     # SOCKS5
```

Every tunnel service must carry the same hardening — the essentials (full
block in `docker-compose.yml`):

```yaml
  tunnel-eu1:
    image: ovpn-pool:latest
    environment:
      TUNNEL_NAME: eu1
      OPENVPN_USER: ${OPENVPN_USER}
      OPENVPN_PASS: ${OPENVPN_PASS}
    volumes:
      - ./profiles/eu1:/profiles:ro          # one .ovpn per tunnel dir
      - ./resolv/eu1.conf:/etc/resolv.conf  # writable resolver (per tunnel)
    cap_drop: [ALL]
    cap_add: [NET_ADMIN, MKNOD]
    security_opt: [no-new-privileges:true]
    read_only: true
    tmpfs: [/run, /tmp]
    # IPv6 must be disabled via the orchestrator: /proc/sys is read-only
    # inside containers, so the image cannot do it itself.
    sysctls:
      net.ipv6.conf.all.disable_ipv6: "1"
      net.ipv6.conf.default.disable_ipv6: "1"
    networks: [ovpn-pool-net]
    restart: unless-stopped
  # copy the tunnel-* block per profile; add its address to
  # traefik/dynamic/ovpn-pool.yml (both :8888 and :1080 backend lists)
```

### DNS

The container controls its own resolver, and resolution only ever happens
**through the tunnel** — never via docker/k8s/cluster/public DNS:

1. **Boot:** the entrypoint resolves the profile's `remote` hostnames (the
   one moment bootstrap DNS is allowed), pins them into the profile, applies
   the firewall, then overwrites `/etc/resolv.conf` with a **dead resolver**
   (`nameserver 127.0.0.1`) — no name resolution succeeds until the tunnel is
   up. The firewall drops 53/udp+tcp on eth0 and lo either way.
2. **Tunnel up:** `tun-up.sh` writes the DNS servers **pushed by the VPN
   server** (openvpn `dhcp-option DNS` → `foreign_option_*`) into
   resolv.conf; the firewall only allows `-o tun0`, so every lookup — direct
   and via tinyproxy/microsocks, which read the same file — exits inside the
   tunnel.

Because the image runs read-only and docker/k8s mount `/etc/resolv.conf`
read-only by default, the **orchestrator must bind-mount it writable**
(compose: a host file per tunnel, `resolv/*.conf`; k8s: emptyDir +
`subPath`). If it isn't, the entrypoint falls back to `/run/resolv.conf` —
harmless, since the firewall blocks every external resolver regardless; the
resolver file is defense-in-depth, the firewall is the enforcement layer.

**Traefik note:** TCP services use `address: host:port` (not `url:`), and
Traefik OSS has no SOCKS5 entrypoint — both protocols go through TCP routers
(TCP pass-through is byte-transparent, so CONNECT and SOCKS5 both work).
Don't configure Traefik `healthCheck` on these backends: it only supports raw
send/expect bytes, and a proxy protocol handshake would falsely mark healthy
backends down. Liveness is the container lifecycle + per-backend
`/status.json`; readiness in k8s gates on tunnel state.

## Adding profiles

1. Drop the `.ovpn` files into a profiles dir (one per tunnel service — or
   put several in one dir; the entrypoint picks the first `*.ovpn` found).
2. One compose service / k8s instance per profile.
3. Profiles with a bare `auth-user-pass` get credentials from
   `OPENVPN_USER`/`OPENVPN_PASS` (written to a 0600 tmpfs file) or
   `AUTH_USER_PASS_FILE` (mounted file, user on line 1, pass on line 2 —
   e.g. a k8s Secret). The entrypoint rewrites the directive to point at it.
4. The entrypoint resolves each `remote` hostname at boot and pins the IPs
   (no bootstrap DNS exists after the firewall applies), then replaces
   `/etc/resolv.conf` with a dead resolver; `tun-up.sh` installs the
   tunnel-pushed DNS once the tunnel is up.

### Environment variables

| var | default | purpose |
|---|---|---|
| `PROFILE_DIR` | `/profiles` | dir with `.ovpn` profile(s) |
| `TUNNEL_NAME` | profile basename | label in status/logs |
| `VPN_SERVERS` | — | override: `"ip/proto/port ..."` (skips resolution) |
| `ECHO_URL` | `https://api.ipify.org` | exit-IP probe, fetched through local tinyproxy |
| `STATUS_PORT` | `8081` | status endpoint |
| `PROXY_HTTP_PORT` | `8888` | tinyproxy |
| `PROXY_SOCKS_PORT` | `1080` | microsocks |
| `MAX_OPENVPN_RESTARTS` | `5` | restarts within window before container exits |
| `RESTART_WINDOW` | `300` | seconds |
| `STUB` | `0` | `1` = test mode: firewall+proxies+local echo, no openvpn |
| `OPENVPN_USER`/`OPENVPN_PASS` | — | creds for bare `auth-user-pass` profiles |
| `AUTH_USER_PASS_FILE` | — | path to mounted user\npass file |

## Kubernetes

Self-contained Kustomize config lives in **`k8s/`** — see
[`k8s/README.md`](k8s/README.md) for apply steps, credentials, and how to wire
your existing Traefik (this app does not bundle or deploy Traefik).

## Node.js consumers

Per-request proxy agents (no global state): `examples/nodejs/proxy-client.mjs`
shows undici `ProxyAgent` (works for both HTTP and SOCKS5), axios `proxy`,
and `socks-proxy-agent` for axios-over-SOCKS5.

## Security posture

**Why root in-container:** tun creation + iptables need it, and `cap_drop:
ALL` removes `CAP_SETUID`/`CAP_SETGID`, so in-container uid dropping is
impossible without re-adding those caps. The boundary is therefore the
capability set + network-namespace isolation, not uid separation:

- caps: `NET_ADMIN` (iptables, tun routing) + `MKNOD` (create
  `/dev/net/tun` in-container instead of hostPath-mounting the host device)
- `no-new-privileges`, `readOnlyRootFilesystem`, tmpfs `/run` + `/tmp`
- no host network/PID/IPC; only mount is the read-only profiles dir
- k8s: `seccompProfile: RuntimeDefault`, pod-level `sysctls` for IPv6

**Leak vectors — all closed and asserted by `test/leak-test.sh`:**

| vector | how it's closed | down-state test |
|---|---|---|
| IPv4 egress | OUTPUT policy DROP; only tun0 + VPN-server endpoints + lo allowed | ✓ blocked |
| IPv6 egress | orchestrator sysctl `disable_ipv6=1` + ip6tables DROP policy | ✓ blocked |
| DNS (A/AAAA/PTR) | dead resolver at boot; udp/tcp 53 DROP on lo+eth0; tunnel DNS only via tun-up | ✓ blocked |
| NTP (udp/123) | explicit DROP on eth0 before lo/established accepts | ✓ blocked (real packet probe) |
| ICMP | no `CAP_NET_RAW` granted → ping can't send | ✓ blocked |
| MTU/routing leaks | tun-mtu/mssfix from profile; no default route except via tun0 | ✓ checked |
| proxy bypass | proxies egress only through their netns; firewall applies to them too | ✓ blocked |
| docker DNS (127.0.0.11) | OUTPUT DROP on udp/tcp 53 covers the DNAT'd resolver path | ✓ blocked |

Run it: `docker exec <container> /usr/local/bin/leak-test.sh down` (or
`kubectl exec`). Mode `up` asserts the inverse with a real tunnel.

## Known limitations

- An `up`/`down` directive inside a user profile is **overridden** by the
  injected `tun-up.sh` (documented, intentional).
- ICMP is blocked by design (no `CAP_NET_RAW`); time sync inside the tunnel
  works (udp/123 via tun0 is allowed), raw ping does not.
- tinyproxy `Allow 0.0.0.0/0`: the trust boundary is the container network /
  k8s NetworkPolicy — never expose proxy ports beyond it.
- microsocks runs anonymous (no auth) for the same reason; add `-u user:pass`
  in `entrypoint.sh` if the port is ever exposed.
- `/etc/resolv.conf` must be bind-mounted writable by the orchestrator
  (compose: host file; k8s: emptyDir+subPath). Docker/k8s keep it read-only
  under a read-only rootfs.
- The **up-state** (real tunnel connected) leak/rotation behavior is verified
  by design and by the `down`-state suite only in CI here: no VPN
  credentials were available in the build environment. Run
  `leak-test.sh up` against a real profile before trusting production exits.
- Dante (the usual Alpine SOCKS5 package, 1.4.4) drops connections during the
  SOCKS5 handshake in this runtime — hence microsocks built from a pinned
  upstream tag (v1.0.5) instead. See report for details.

## Testing

```sh
./test/smoke-test.sh          # build + stub pool + traefik: rotation, SOCKS5, down-state leak suite
./test/leak-test.sh down      # inside any running container
./test/leak-test.sh up        # inside a real tunnel container (needs creds)
```

CI: `.github/workflows/build-image.yml` runs this suite on push (master/main)
and `v*` tags, then publishes the image to GHCR (`ghcr.io/nova-orion/ovpn-pool`
by default — adjust `IMAGE_NAME` there); the push is gated on the suite.
Tags: branch name, `v<X.Y.Z>` + `<X.Y.Z>` on tags, `sha-<short>`, and
`latest` on the default branch. Stub mode (`STUB=1`) exercises the real
firewall + proxies without VPN credentials, so the suite runs headless in CI.