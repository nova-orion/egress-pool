# vpn-pool — Kubernetes configuration

Self-contained Kustomize config for running the Gluetun tunnel pool on
Kubernetes. One Gluetun Deployment per tunnel (custom-provider
`.ovpn` profile each), hardened per the security posture in the repo
README. **Traefik is not bundled** — it already exists in the cluster;
see "Traefik wiring" below.

```
k8s/
├── README.md
└── apps/
    ├── base/vpn-pool/          # env-agnostic single-tunnel app
    │   ├── kustomization.yaml
    │   ├── deployment.yaml     # one Gluetun container, hardened
    │   └── service.yaml        # ClusterIP: 8888 http, 1080 socks, 9999 health
    └── overlay/vpn-pool/       # environment-specific
        ├── kustomization.yaml  # namespace, instances, creds secret, netpol
        ├── namespace.yaml
        ├── network-policy.yaml # Cilium: ingress from Traefik only
        ├── creds.example       # template for the encrypted creds file
        ├── traefik-routers.example.yaml  # TCP router config for your Traefik
        └── instances/          # one dir per tunnel (nameSuffix + profile)
            ├── ch-zur/
            └── au-syd/
```

## The image

The Deployment pulls the upstream `qmcgaw/gluetun:latest` image. There is
no custom image to build or push. `:latest` is deliberate: SOCKS5 was
re-added on master (PR #3336, 2026-05-21) and is absent from every release
tag (v3.41.3 has no SOCKS5 at all) — confirmed by E2E.

## Apply

```sh
cd apps/overlay/vpn-pool
cp creds.example creds        # then edit: OPENVPN_USER=..., OPENVPN_PASSWORD=...
$EDITOR creds

kubectl kustomize . | kubectl apply -f -     # or: kubectl apply -k .
```

For a gitOps/Flux setup, point a Flux Kustomization at this directory
(`path` relative to your git root, e.g. `./vpn-pool/k8s/apps/overlay/vpn-pool`),
enable `prune: true`, and add sops decryption if you encrypt `creds` in git.

## Credentials

`creds` is a `KEY=VALUE` file (`OPENVPN_USER`, `OPENVPN_PASSWORD`). The
overlay's `secretGenerator` uses `envs:` — one Secret key per variable —
and the Deployment consumes them via `secretKeyRef` into the env vars
Gluetun expects. If you keep `creds` in git, encrypt it (e.g. `sops
--encrypt --in-place creds`).

## Profiles

Each instance's `custom.conf` must be **IP-pinned** — Gluetun's firewall
blocks initial DNS, so the first `remote` must be an IP. Generate it with
`tools/pin-profile.sh <real>.ovpn <output>` from the repo root. The
shipped instance profiles are sanitized placeholders. Relative file
references (`ca ca.crt`) don't work in Gluetun: use absolute `/gluetun/...`
paths.

## Traefik wiring

This app does not deploy or patch Traefik. Your existing Traefik needs two
TCP entrypoints and routes to the tunnel Services:

1. Entrypoints (static config): `--entrypoints.httpproxy.address=:8888`
   and `--entrypoints.socks.address=:1080`
2. Copy `traefik-routers.example.yaml` into your Traefik's file-provider
   directory (or apply it wherever your Traefik reads file-provider
   config), and keep its backend addresses in sync with `instances/`.

TCP routers for both protocols (Traefik OSS has no SOCKS5 entrypoint; TCP
pass-through is byte-transparent). TCP services use `address: host:port`,
not `url:`. Don't add Traefik `healthCheck` to these backends — Gluetun's
health server (`:9999`, 200 up / 500 down) drives the k8s probes instead.

## Adding / removing tunnels

Copy an existing instance dir, drop in the pinned `custom.conf`, register
it in the overlay `kustomization.yaml`, and add its Service to your
Traefik router config (both `:8888` and `:1080` backend lists). Removing
= reverse; `prune: true` cleans up.

## Validation performed

- `kubectl kustomize apps/overlay/vpn-pool` builds clean; instance
  `nameSuffix` + built-in nameReference rewriting verified (volume
  `secretName` follows the generated profile Secret name).
- Security context asserted in rendered output: caps drop-ALL +
  `NET_ADMIN, CHOWN, CAP_SETPCAP, CAP_SETUID, CAP_SETGID, NET_RAW`
  (each proven necessary by E2E), `hostPath` `/dev/net/tun`, IPv6 sysctls,
  RuntimeDefault seccomp, health probes on `:9999`.

## Notes / intentional choices

- **Readiness probe is HTTP GET `/` on `:9999`** — Gluetun's health server
  returns 200 when the tunnel is up and 500 when down, so a down tunnel is
  pulled from Traefik's backends (fail closed). `HEALTH_SERVER_ADDRESS`
  is set to `0.0.0.0:9999` so kubelet probes (which dial the pod IP) work;
  the default `127.0.0.1:9999` only serves loopback.
- **App CiliumNetworkPolicy egress allows all entities.** VPN server IPs
  are dynamic and can't be enumerated in a policy. Gluetun's kill-switch
  firewall (applied before the tunnel starts) is the real egress
  enforcement layer. The policy restricts the ingress side (Traefik only).
- **IPv6 is disabled via pod `sysctls`** (`net.ipv6.conf.*.disable_ipv6`,
  kubelet-safe namespaced sysctls), not from inside the container.
- **No TLS termination here.** This app is a raw TCP forward proxy; TLS
  stays end-to-end between the client and the destination.
- **Gluetun's rootfs is writable** (`readOnlyRootFilesystem: false`):
  Gluetun writes `/etc/openvpn/target.ovpn` at runtime. Caps + netns
  isolation are the boundary.