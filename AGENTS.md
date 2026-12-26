# AGENTS.md

Rules and context for AI agents working in this repository (`egress-pool`).

## Repo shape

- `vpn-pool/` — the service: Gluetun wrappers (compose + Kustomize), Traefik TCP wiring, E2E fixtures. No VPN code of its own.
  microsocks + kill switch), docker glue scripts, traefik TCP-router config,
  k8s Kustomize config (`k8s/`), tests (`test/`), node consumer example.
- `test-profiles/` — real OpenVPN `.ovpn` profiles supplied by the user
  (config + CA only, no credentials). Read-only reference; don't modify.
- `tmp/` — working reports (e.g. `vpn-pool-report.md`). Scratch space;
  safe to read/write.

## Rules

- **Never run git operations** (no init/commit/push/checkout) in this repo or
  any other repo without explicit user permission. This repo is not a git
  repo.
- **No generator scripts.** Sample manifests/compose files are hand-written;
  don't add script-based manifest generation.
- Shell glue is POSIX `sh` (busybox/ash compatible — no bashisms in
  `docker/*.sh`); validate with `sh -n` after edits.
- Keep the k8s config self-contained: base + overlay Kustomize under
  `k8s/apps/`, no references to external repos or convention guides, and
  `#! adjust` markers for environment-specific values (registry tag, IPs).
  Traefik is assumed to pre-exist in the cluster — provide router config,
  don't bundle a Traefik deployment.
- Validate k8s/traefik option names by rendering (`kubectl kustomize`) or
  against upstream docs before claiming they work. Traefik TCP services use
  `address: host:port`, not `url:`.
- Security-critical: capabilities are capped at `NET_ADMIN` + `MKNOD`; don't
  add caps, host mounts, or host networking without a documented reason.
  Leak-prevention changes must keep `test/leak-test.sh` green (run it in the
  smoke test).
- Credentials: never bake into the image or commit plaintext; the k8s `creds`
  file is sops-encrypted (HC Vault, `sops-hcvault` key).

## Testing

```sh
cd vpn-pool
./test/smoke-test.sh        # full stub-pool + traefik suite (rotation, SOCKS5, leak)
./test/smoke-test.sh 1 -k   # keep the stack up for manual debugging
docker exec <container> /usr/local/bin/leak-test.sh down|up
kubectl kustomize vpn-pool/k8s/apps/overlay/vpn-pool   # needs a `creds` file present
```

The smoke test builds the image every run (~1–2 min) and tears the stack down
on exit unless `-k`. Stub mode (`STUB=1`) exercises the real firewall +
proxies without VPN credentials.

## Gotchas learned the hard way (don't re-litigate)

- Alpine's `dante-server` 1.4.4 drops SOCKS5 connections in this runtime —
  use microsocks (pinned build in the Dockerfile), don't switch back to dante.
- Traefik TCP services take `address: host:port`, not `url:`.
- `/proc/sys` is read-only in containers: IPv6 disable must come from
  orchestrator sysctls (compose `sysctls:` / k8s `securityContext.sysctls`).
- busybox `printf` handles `\0NNN` octal; `nc -u` always exits 0 (UDP) — the
  NTP leak probe sends a real packet and checks for response bytes.
- `curl` exits 0 on HTTP error pages — leak tests use `-f`.
- thttpd doesn't work on a read-only rootfs; `mini-http.sh` (nc loop) is the
  status/echo server.
- kustomize's built-in nameReference rewrites volume `secretName` under
  `nameSuffix` — no extra kustomizeconfig needed for instance secrets.