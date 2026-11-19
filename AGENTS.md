# AGENTS.md

Guidance for coding agents (and humans) working on this repository.

## What this is

A Bash deployer that turns a fresh **Debian 13 (trixie)** server into a
**VMess + WebSocket + TLS** proxy:

```
client ──TLS:443──▶ Caddy ──(path == WS_PATH, Upgrade: websocket)──▶ sing-box 127.0.0.1:LOCAL_PORT
                       └──(anything else)──▶ static decoy site (/var/www/proxysetup)
```

- **sing-box** (SagerNet, official GitHub release `.deb`) runs the VMess inbound on localhost only.
- **Caddy** (official Cloudsmith apt repo) obtains Let's Encrypt certs automatically and terminates TLS.
- **proxyctl** is the operator CLI: status, connection info, Clash/Mihomo YAML.

## Repository layout

| Path | Role |
|---|---|
| `install.sh` | Root-only installer. Idempotent. `sudo ./install.sh -d <domain> [-e email] [--regen]` |
| `proxyctl` | CLI installed to `/usr/local/bin/proxyctl` |
| `lib/common.sh` | Shared helpers **and the only place config writers live** (`write_singbox_config`, `write_caddyfile`, `install_singbox`, state handling). Sourced by both scripts. |
| `www/index.html` | Decoy placeholder page |
| `tests/dryrun.sh` | Container test: config validation + real tunnel through mihomo |
| `tests/e2e-systemd.sh` | Full install/proxyctl lifecycle under systemd in Docker |
| `README.md` | User-facing docs |

## Paths on the target server

| Path | Contents |
|---|---|
| `/etc/proxysetup/state.env` | `DOMAIN EMAIL UUID WS_PATH LOCAL_PORT SINGBOX_VERSION INSTALLED_AT` — mode 600, root only |
| `/etc/sing-box/config.json` | sing-box config (generated) |
| `/etc/caddy/Caddyfile` | Caddy config (generated) |
| `/var/www/proxysetup/` | Decoy web root |
| `/usr/local/bin/proxyctl` | CLI |
| `/usr/local/lib/proxysetup/common.sh` | Installed copy of `lib/common.sh` |

## Conventions

- Bash only; every script starts with `set -euo pipefail`. No Python/Go runtime dependencies.
- Must pass `shellcheck` with no warnings.
- Config-generation logic lives **only** in `lib/common.sh`; `install.sh` and `proxyctl` call it.
- `install.sh` must remain idempotent: re-running it keeps the existing UUID / WS path / port
  from `state.env` unless `--regen` is passed.
- Never print secrets to logs unnecessarily, and never commit generated configs or `state.env`
  (`.gitignore` blocks `*.yaml` and `state.env`).
- Generate JSON with `jq`, not string concatenation.
- Downloads go into a fresh `mktemp -d` directory that is removed afterwards.

## Testing

1. `shellcheck -x -P SCRIPTDIR/.. install.sh proxyctl lib/common.sh tests/*.sh` (no warnings allowed;
   `docker run --rm -v "$PWD:/mnt:ro" -w /mnt koalaman/shellcheck:stable ...` if not installed)
2. `docker run --rm -v "$PWD:/src:ro" debian:trixie bash /src/tests/dryrun.sh`: installs the
   packages via `lib/common.sh`, validates the generated configs, runs sing-box + Caddy for
   `localhost`, and tunnels a real HTTPS request through **mihomo** using the `proxyctl clash` output.
3. `./tests/e2e-systemd.sh`: runs `install.sh` and every `proxyctl` command (status, regen,
   update, uninstall) under systemd in Docker, using `proxy.internal` (Caddy internal CA).
   The certificate-expiry line is expected to show ✘ there, because internal certs live ~12h.
4. Before a release: a real Debian 13 VPS with DNS pointing at it. Install, check that
   `proxyctl status` is all ✔, then run `proxyctl clash > c.yaml && mihomo -f c.yaml` locally and
   `curl -x http://127.0.0.1:7890 https://api.ipify.org` should return the VPS IP.

## Gotchas (learned the hard way)

- The sing-box `.deb` ships `/etc/sing-box/config.json` as a **dpkg conffile** containing a sample
  public shadowsocks inbound. We overwrite it, so package installs must use
  `--force-confdef --force-confold` (otherwise upgrades stall on a prompt).
- The packaged unit runs `sing-box -C /etc/sing-box`, which **merges every `*.json`** in that
  directory. Never leave other JSON files there (`write_singbox_config` refuses to continue if any exist).
- The unit runs as `User=sing-box`, so config.json must be group-readable by `sing-box`
  (`root:sing-box 640`). The Caddyfile is `root:caddy 640`.
- The postinst needs `systemd-sysusers`, which minimal container images lack.
- `proxyctl status` exits non-zero when any check fails. Under `pipefail`, capture its output
  before grepping it.

## Commit style — Conventional Commits 1.0.0

```
type(scope): imperative lowercase summary, no trailing period (≤72 chars)

Optional body explaining *why*.

Optional footers (e.g. BREAKING CHANGE: ...)
```

- **types:** `feat`, `fix`, `docs`, `chore`, `refactor`, `test`, `ci`
- **scopes:** `lib`, `installer`, `cli`, `web`, `tests`, `docs`, `repo`
- Breaking changes: `!` after type/scope plus a `BREAKING CHANGE:` footer.
- One logical change per commit.
