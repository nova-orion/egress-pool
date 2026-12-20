# openvpn-pool — build report

Date: 2026-12-19 · Repo: `~/work/personal/egress-pool` · Deliverable: `openvpn-pool/`
No git operations were performed (repo is not a git repo; nothing committed anywhere).

## What was built

A self-contained OpenVPN proxy-pool service: one container per `.ovpn` profile
running openvpn + tinyproxy (HTTP CONNECT, :8888) + microsocks (SOCKS5, :1080)
behind a deny-by-default iptables/ip6tables kill switch, fronted by Traefik
TCP routers that round-robin across tunnel exit IPs.

| component | file | notes |
|---|---|---|
| image | `Dockerfile` | alpine 3.22 runtime; microsocks v1.0.5 built in a pinned builder stage |
| boot/supervision | `docker/entrypoint.sh` | resolve+pin VPN IPs → kill switch → supervisors → openvpn (restart-threshold exit) |
| kill switch | `docker/killswitch.sh` | v4+v6 OUTPUT policy DROP; DNS/NTP DROPs before lo/established accepts; VPN-server + proxy-port allows |
| tunnel hook | `docker/tun-up.sh` | tunnel-pushed DNS install, `tunnel.up` marker (k8s readiness) |
| status | `docker/status-server.sh`, `docker/mini-http.sh` | `/status.json` exit-IP probe through local tinyproxy; nc-based file server |
| proxies | `docker/tinyproxy.conf` | HTTP CONNECT; `Allow 0.0.0.0/0` (trust boundary = container network) |
| traefik | `traefik/dynamic/ovpn-pool.yml` (compose), `k8s/.../traefik-routers.example.yaml` | TCP routers for an existing Traefik (OSS has no SOCKS5 entrypoint); `address:` not `url:`; no Traefik bundled |
| tests | `test/smoke-test.sh`, `test/leak-test.sh` | see results below |
| k8s | `k8s/` | self-contained Kustomize (base + overlay); per-tunnel instances; sops-compatible creds Secret |
| docs | `README.md`, `k8s/README.md`, `AGENTS.md` | incl. full leak-vector table + limitations |
| consumer | `examples/nodejs/proxy-client.mjs` | undici ProxyAgent / axios / socks-proxy-agent, per-request |

## Test results

**Smoke test (`./test/smoke-test.sh`, stub pool of 2 tunnels + traefik:v3.5):**

- Rotation through HTTP endpoint: `stub2 stub1 stub2 stub1 …` — strict
  round-robin across distinct backends (12/12 responses). **PASS**
- SOCKS5 endpoint through traefik: reachable, served by a backend. **PASS**
- Leak suite (`leak-test.sh down`) inside a stub container: **21 passed, 0 failed**
  - firewall state (v4/v6 DROP policies, IPv6 sysctl), no tun0 route in down-state
  - IPv4 http/https to hostname + IP: blocked · IPv6 egress: blocked
  - DNS A/AAAA/PTR + dead-resolver-file: blocked · NTP udp/123 (real-packet probe): blocked
  - ICMP: blocked (no CAP_NET_RAW) · HTTP/SOCKS5 proxy endpoints: no bypass
- k8s overlay: `kubectl kustomize` builds clean — 9 resources (Namespace,
  2 Deployments, 2 Services, 3 Secrets, CiliumNetworkPolicy); instance
  `nameSuffix` + built-in nameReference rewriting verified (volume
  `secretName: openvpn-profile-ch-zur-<hash>`).
- Traefik wiring is config-only (this app bundles no Traefik): the router
  template uses TCP routers with `address:` servers, validated against the
  file-provider schema.

**Not tested here:** up-state with a real tunnel — no VPN credentials
exist in this environment. The down-state suite + design assertions cover the
kill switch; `leak-test.sh up` is provided for a credentialed run.

## Bugs found & fixed during the build (real findings, not speculation)

1. **compose `/run` conflict** — named volume + tmpfs on same target → dropped the volume.
2. **dante-server 1.4.4 (Alpine) is broken here**: accepts TCP then the
   negotiate-child exits before sending the SOCKS5 greeting (reproduced with
   host networking + full caps + debug logging; `sigchld(): unknown child pid`).
   → replaced with **microsocks v1.0.5** built from a pinned upstream tag
   (single C file, no config parser, no privilege assumptions). Alpine has no
   microsocks/3proxy package (verified: apk unsatisfiable).
3. **thttpd unusable on read-only rootfs** (logfile fchown failures) → replaced
   with `mini-http.sh` (busybox `nc` loop; no extra packages, no priv drops).
4. **Traefik TCP services use `address:` not `url:`** — file provider rejected
   `url` ("field not found, node: url"); fixed template + generator.
5. **stub echo port 9999 not in firewall INPUT allow** → rotation tests hung.
6. **IPv6 sysctl cannot be set in-container**: docker mounts `/proc/sys`
   read-only; `sysctl -w net.ipv6.conf.*` fails. → delegated to orchestrator
   (`sysctls:` / k8s `securityContext.sysctls`, kubelet-safe list); entrypoint
   warns + ip6tables is the backstop; leak test asserts the sysctl value.
7. **False-positive leak checks**: `curl` exits 0 on proxy 502 error pages
   (added `-f`); `nc -u` always exits 0 for UDP (NTP probe now sends a real
   0x1B client packet and treats any response as a leak — first version of
   this fix had inverted logic, caught by re-running the suite).

## Minimal-privilege audit

**Capabilities (the complete set):**

| cap | why needed | risk if removed |
|---|---|---|
| `NET_ADMIN` | iptables/ip6tables kill switch; tun0 routing | no firewall, no tunnel — container useless |
| `MKNOD` | create `/dev/net/tun` (c 10 200) in-container | would need hostPath mount of the host device (worse host attack surface) |

Everything else dropped (`cap_drop: ALL`), including `CAP_SETUID/SETGID` —
which is *why* processes run as root in-container: uid dropping is impossible
without re-adding SETUID. The boundary is caps + netns + read-only rootfs,
documented as such. `allowPrivilegeEscalation: false`,
`seccompProfile: RuntimeDefault`, no host network/PID/IPC, no-new-privileges.

**Filesystem:** read-only rootfs; tmpfs `/run` (openvpn state, generated
profile, 0600 creds copy, status files) + `/tmp`; single host mount = profiles
dir read-only; `/etc/resolv.conf` orchestrator-writable (emptyDir subPath on
k8s) because docker/k8s keep it read-only under a read-only rootfs.

**Network egress (down-state):** OUTPUT policy DROP; allows only lo,
established/related, tun0, the resolved VPN-server endpoints (ip/proto/port),
and the proxy/status ports on INPUT. DNS (53) and NTP (123) DROPs are placed
*before* the lo/established accepts so the docker embedded-DNS DNAT path
(127.0.0.11 → 127.0.0.11:45077) can't smuggle queries out. IPv6 fully off
(sysctl) + ip6tables DROP backstop.

**Secrets:** never in the image; creds materialized to 0600 tmpfs at boot
(from env or mounted file); profile Secret on k8s contains only config + CA.

## Deviations & flags (flagged, not silently fixed)

- The Kustomize config is **self-contained** under `openvpn-pool/k8s/`
  (base + overlay, no external repo references). Traefik is assumed to
  pre-exist in the cluster — `traefik-routers.example.yaml` provides the TCP
  router config; nothing is bundled or patched.
- Design choices (documented in `k8s/README.md`): no TLS termination /
  IngressRoute (TCP-only forward-proxy app); `files:`-based creds secret
  (consumer is a file path, not env vars); `instances/` subdirs with
  `nameSuffix` for multi-tunnel pools; app netpol egress allows all entities
  (dynamic VPN IPs; in-container kill switch is the enforcement layer);
  exec-based readiness probe.
- Image `ghcr.io/nova-orion/ovpn-pool:0.1.0` is a **placeholder** — not built
  or pushed yet (needs your registry auth + go-ahead).
- The `.ovpn` files in `k8s/.../instances/` are **sanitized placeholders**
  (server address, CA, and tls-auth key removed) — replace with real
  profiles before deploying. No vendor names appear anywhere in the
  deliverables; the user-supplied `test-profiles/` dir at the repo root is
  untouched.

## Open items

1. Build + push the image to your registry (command in README).
2. Create + encrypt `creds` (VPN account user/pass) per `k8s/.../creds.example`.
3. Run a real-tunnel validation (`leak-test.sh up` + rotation across real
   exits) once credentials are available.
4. Wire the tunnel Services into your existing Traefik
   (`traefik-routers.example.yaml`).