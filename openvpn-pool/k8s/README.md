# openvpn-pool — Kubernetes configuration

Self-contained Kustomize config for running the openvpn-pool tunnel pool on
Kubernetes. One Deployment per tunnel (one `.ovpn` profile each), hardened
per the security posture in the repo README. **Traefik is not bundled** — it
is assumed to already exist in the cluster; see "Traefik wiring" below.

```
k8s/
├── README.md
└── apps/
    ├── base/openvpn-pool/          # env-agnostic single-tunnel app
    │   ├── kustomization.yaml
    │   ├── deployment.yaml         # one tunnel container, hardened
    │   └── service.yaml            # ClusterIP: 8888 http, 1080 socks, 8081 status
    └── overlay/openvpn-pool/       # environment-specific
        ├── kustomization.yaml      # namespace, instances, creds secret, netpol
        ├── namespace.yaml
        ├── network-policy.yaml     # Cilium: ingress from Traefik only
        ├── creds.example           # template for the encrypted creds file
        ├── traefik-routers.example.yaml  # TCP router config for your Traefik
        └── instances/              # one dir per tunnel (nameSuffix + profile)
            ├── ch-zur/
            └── au-syd/
```

## The image

The Deployment pulls `ghcr.io/nova-orion/ovpn-pool:0.1.0` (placeholder tag —
built from this repo's `Dockerfile`, not yet pushed anywhere):

```sh
cd ../..   # openvpn-pool repo root
docker build -t ghcr.io/nova-orion/ovpn-pool:0.1.0 .
docker push ghcr.io/nova-orion/ovpn-pool:0.1.0
```

## Apply

```sh
cd apps/overlay/openvpn-pool
cp creds.example creds        # then edit: line 1 username, line 2 password
$EDITOR creds

kubectl kustomize . | kubectl apply -f -     # or: kubectl apply -k .
```

For a gitOps/Flux setup, point a Flux Kustomization at this directory
(`path` relative to your git root, e.g. `./openvpn-pool/k8s/apps/overlay/openvpn-pool`),
enable `prune: true`, and add sops decryption if you encrypt `creds` in git.

## Credentials

The `creds` file is **verbatim, exactly two lines** — username on line 1,
password on line 2 (openvpn's native `auth-user-pass` format). No keys,
no quoting, no comments: the entrypoint copies the file **as-is** into
openvpn's creds file, so it must be in openvpn's format:

```text
your-openvpn-username
your-openvpn-password
```

The overlay maps the whole file into one Secret key with `secretGenerator`
(`key=localfile` syntax — `auth=creds` means Secret key `auth`, file `creds`):

```yaml
secretGenerator:
  - name: openvpn-creds
    files:
      - auth=creds
```

kustomize renders that as (name gets a content-hash suffix):

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: openvpn-creds-dm6dtg9tt8
  namespace: openvpn-pool
type: Opaque
data:
  auth: ZGVtby11c2VyCmRlbW8tcGFzcwo=   # base64 of the two lines
```

The Deployment projects that key as a file — `items:` maps *which Secret key*
to *which filename* under the mount path:

```yaml
volumes:
  - name: creds
    secret:
      secretName: openvpn-creds      # rewritten to the hashed name above
      items:
        - key: auth                  # Secret key
          path: auth                 # filename inside the mount
# volumeMount: { name: creds, mountPath: /run/creds }
# env: AUTH_USER_PASS_FILE=/run/creds/auth   (mountPath + path)
```

Full flow: `creds` file → Secret key `auth` → `/run/creds/auth` → entrypoint
copies verbatim to `/run/ovpn-pool/creds` (0600, tmpfs) → the profile's bare
`auth-user-pass` directive is rewritten to point at it. Credentials never
enter the image. If you keep `creds` in git, encrypt it (e.g. `sops
--encrypt --in-place creds`).

Why `files:` and not `envs:`: the consumer is a single file path that openvpn
reads verbatim. `files:` maps whole-file → one key with zero glue; `envs:`
would split `KEY=VALUE` lines into per-variable keys that still need
assembling into a file — and our format isn't `KEY=VALUE` anyway.

## Traefik wiring

This app does not deploy or patch Traefik. Your existing Traefik needs two
TCP entrypoints and routes to the tunnel Services:

1. Entrypoints (static config), e.g.:
   `--entrypoints.httpproxy.address=:8888` and `--entrypoints.socks.address=:1080`
2. Copy `traefik-routers.example.yaml` into the file-provider directory your
   Traefik watches (or apply it wherever your Traefik reads file-provider
   config), and keep its backend addresses in sync with `instances/`.

Why TCP routers for both protocols: Traefik OSS has no SOCKS5 entrypoint, and
TCP pass-through is byte-transparent, so HTTP CONNECT and SOCKS5 both work
over the same mechanism. TCP services use `address: host:port` (not `url:`).
Don't add Traefik `healthCheck` to these backends — it only supports raw
send/expect bytes and would falsely mark healthy backends down (liveness is
the container lifecycle; readiness gates on tunnel state via the exec probe).

## Adding / removing tunnels

Each tunnel is an instance dir: copy an existing one, drop in the `.ovpn`,
rename the suffix (`nameSuffix`) + `TUNNEL_NAME`, register it in the overlay
`kustomization.yaml`, and add its Service to your Traefik router config (both
the `:8888` and `:1080` backend lists). Removing = reverse; `prune: true`
cleans up.

**The `.ovpn` files in `instances/` are sanitized placeholders** (server
address, CA certificate, and tls-auth static key removed). Replace each with
your provider's real profile before deploying — the Kustomize build renders
fine either way, but the tunnel won't connect until a real profile is in place.

## Validation performed

- `kubectl kustomize apps/overlay/openvpn-pool` builds clean; instance
  `nameSuffix` + kustomize's built-in nameReference rewriting verified
  (volume `secretName` follows the generated profile Secret name).
- The base Deployment's security context (caps `NET_ADMIN`+`MKNOD` only,
  drop ALL, read-only rootfs, safe sysctls for IPv6, exec readiness probe) is
  asserted in the rendered output.

## Notes / intentional choices

- **Readiness probe is `exec`** (`test -f /run/ovpn-pool/tunnel.up`) rather
  than HTTP: the status server answers every connection identically and
  can't vary status code by path. A down tunnel is pulled from Traefik's
  backends — fail closed.
- **App CiliumNetworkPolicy egress allows all entities.** VPN server IPs are
  dynamic (profiles resolve the provider's endpoints at boot; providers rotate
  them) and can't be enumerated in a policy. The container's deny-by-default
  iptables kill switch — applied before any daemon starts, re-applied on every
  openvpn restart, asserted by `test/leak-test.sh` — is the real egress
  enforcement layer. The policy restricts the ingress side (Traefik only).
- **IPv6 is disabled via pod `sysctls`** (`net.ipv6.conf.*.disable_ipv6`,
  kubelet-safe namespaced sysctls), not from inside the container: `/proc/sys`
  is read-only in containers. The image's ip6tables DROP policy is the
  in-container backstop.
- **No TLS termination here.** This app is a raw TCP forward proxy; TLS stays
  end-to-end between the client and the destination.