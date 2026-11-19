#!/usr/bin/env bash
# tests/e2e-systemd.sh — run the real install.sh / proxyctl lifecycle under systemd in Docker.
#
#   ./tests/e2e-systemd.sh          (from the repo root, on a machine with Docker)
#
# Uses DOMAIN=proxy.internal so Caddy issues from its internal CA (no ACME / public DNS).
# Expected: everything passes except the certificate-expiry check, because internal-CA
# leaf certificates live ~12h (Let's Encrypt certs on a real server live 90 days).
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
IMAGE=proxysetup-systemd:trixie
NAME=proxysetup-e2e-$$

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  echo "--- building $IMAGE"
  docker rm -f "${NAME}-build" >/dev/null 2>&1 || true
  docker run --name "${NAME}-build" debian:trixie bash -c \
    'apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq systemd systemd-sysv dbus >/dev/null'
  docker commit "${NAME}-build" "$IMAGE" >/dev/null
  docker rm "${NAME}-build" >/dev/null
fi

echo "--- booting systemd container"
docker run -d -t --name "$NAME" --privileged -e container=docker --cgroupns=private \
  --tmpfs /run --tmpfs /run/lock --tmpfs /tmp -v "${REPO}:/src:ro" \
  "$IMAGE" /usr/lib/systemd/systemd >/dev/null
for _ in $(seq 1 30); do
  s=$(docker exec "$NAME" systemctl is-system-running 2>/dev/null || true)
  [[ $s == running || $s == degraded ]] && break
  sleep 1
done

docker exec "$NAME" bash -euo pipefail -c '
pass() { printf "\e[32mPASS\e[0m %s\n" "$*"; }
fail() { printf "\e[31mFAIL\e[0m %s\n" "$*"; exit 1; }
uuid() { grep ^UUID= /etc/proxysetup/state.env; }

echo "127.0.0.1 proxy.internal" >>/etc/hosts

echo "--- install"
/src/install.sh -d proxy.internal --skip-dns-check >/tmp/install.log 2>&1 || { tail -40 /tmp/install.log; fail "install.sh"; }
pass "install.sh completed"
cp /var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt /usr/local/share/ca-certificates/caddy-local.crt
update-ca-certificates >/dev/null 2>&1

out=$(proxyctl status || true); echo "$out"
for want in "sing-box .* active" "caddy .* active" "listening on 127.0.0.1" \
            "trusted HTTPS handshake succeeds" "decoy site / → HTTP 200" "101 Switching Protocols"; do
  grep -qE "✔ .*${want}" <<<"$out" && pass "status: $want" || fail "status: $want"
done

[[ $(stat -c "%a %U:%G" /etc/proxysetup/state.env) == "600 root:root" ]] && pass "state.env 600 root:root" || fail "state.env perms"
[[ $(stat -c "%a %G" /etc/sing-box/config.json) == "640 sing-box" ]] && pass "config.json 640 :sing-box" || fail "config.json perms"
[[ $(stat -c "%a %G" /etc/caddy/Caddyfile) == "640 caddy" ]] && pass "Caddyfile 640 :caddy" || fail "Caddyfile perms"

echo "--- idempotent re-run"
u1=$(uuid); /src/install.sh -d proxy.internal --skip-dns-check >/dev/null 2>&1
[[ $(uuid) == "$u1" ]] && pass "re-run keeps UUID" || fail "re-run changed UUID"

echo "--- regen"
proxyctl regen >/dev/null; [[ $(uuid) != "$u1" ]] && pass "regen rotates UUID" || fail "regen"
out=$(proxyctl status || true); grep -q "✔ .*101 Switching" <<<"$out" && pass "WS works after regen" || fail "WS after regen"
proxyctl clash | grep -q "$(uuid | cut -d= -f2)" && pass "clash uses new UUID" || fail "clash uuid"

echo "--- update (conffile kept)"
u2=$(uuid); proxyctl update >/dev/null 2>&1
grep -q "\"vmess\"" /etc/sing-box/config.json && [[ $(uuid) == "$u2" ]] && pass "update keeps config" || fail "update"
systemctl is-active --quiet sing-box && pass "sing-box active after update" || fail "sing-box after update"

echo "--- uninstall"
proxyctl uninstall -y >/dev/null
for p in /usr/local/bin/proxyctl /usr/bin/sing-box /usr/bin/caddy /etc/proxysetup /etc/sing-box /etc/caddy; do
  [[ ! -e $p ]] || fail "left behind: $p"
done
pass "uninstall removed everything"
'
echo
printf '\e[32mPASS\e[0m all systemd e2e checks\n'
