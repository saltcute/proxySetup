#!/usr/bin/env bash
# tests/dryrun.sh — functional test of the generated configs without systemd or ACME.
#
#   docker run --rm -v "$PWD:/src:ro" debian:trixie bash /src/tests/dryrun.sh
#
# Installs sing-box + Caddy with the real installers from lib/common.sh, generates the
# configs for DOMAIN=localhost (Caddy uses its internal CA), runs both daemons in the
# foreground, then tunnels a request through Mihomo using the YAML from `proxyctl clash`.
set -euo pipefail

SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
PIDS=()
cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done; rm -rf "$WORK"; }
trap cleanup EXIT

pass() { printf '\e[32mPASS\e[0m %s\n' "$*"; }
fail() { printf '\e[31mFAIL\e[0m %s\n' "$*"; exit 1; }
# expect ACTUAL EXPECTED DESCRIPTION [LOGFILE]
expect() {
  if [[ "$1" == "$2" ]]; then pass "$3"; else
    [[ -n "${4:-}" ]] && tail -n 30 "$4"
    fail "$3 (got: $1, want: $2)"
  fi
}

[[ $EUID -eq 0 ]] || fail "run as root (inside a throwaway container)"

echo "--- installing prerequisites"
apt-get update -q >/dev/null
DEBIAN_FRONTEND=noninteractive apt-get install -y -q \
  curl ca-certificates jq gnupg openssl iproute2 gzip \
  debian-keyring debian-archive-keyring apt-transport-https >/dev/null

# shellcheck source=lib/common.sh
source "${SRC}/lib/common.sh"

echo "--- installing sing-box and caddy via lib/common.sh"
install_singbox ""
install_caddy

echo "--- generating configs"
# shellcheck disable=SC2034  # consumed by lib/common.sh writers
DOMAIN=localhost EMAIL="" UUID=$(random_uuid) WS_PATH=$(random_ws_path) LOCAL_PORT=$(random_free_port)
# shellcheck disable=SC2034
INSTALLED_AT=$(date -u +%FT%TZ)
save_state
install -d "$WEB_ROOT" && install -m 644 "${SRC}/www/index.html" "${WEB_ROOT}/index.html"
write_singbox_config && pass "sing-box config validates (sing-box check)"
write_caddyfile && pass "Caddyfile validates (caddy validate)"
expect "$(stat -c %a "$STATE_FILE")" 600 "state.env is mode 600"

echo "--- starting daemons"
sing-box run -c "$SINGBOX_CONF" >"${WORK}/sing-box.log" 2>&1 & PIDS+=($!)
caddy run --adapter caddyfile --config "$CADDYFILE" >"${WORK}/caddy.log" 2>&1 & PIDS+=($!)
for _ in $(seq 1 30); do
  curl -ks -o /dev/null https://localhost/ && break
  sleep 1
done

code=$(curl -ks -o /dev/null -w '%{http_code}' https://localhost/)
expect "$code" 200 "decoy site / → 200" "${WORK}/caddy.log"

code=$(curl -ks -o /dev/null -w '%{http_code}' "https://localhost${WS_PATH}")
expect "$code" 404 "WS path without Upgrade headers → 404 (not exposed)"

code=$(curl -k --http1.1 -s -o /dev/null -w '%{http_code}' --max-time 3 \
  -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
  -H "Sec-WebSocket-Key: $(head -c 16 /dev/urandom | base64)" \
  "https://localhost${WS_PATH}" || true)
expect "$code" 101 "WS handshake through Caddy → 101" "${WORK}/sing-box.log"

echo "--- proxyctl info / clash"
expect "$(bash "${SRC}/proxyctl" info | grep -c "$UUID")" 1 "proxyctl info shows uuid"
bash "${SRC}/proxyctl" clash -o "${WORK}/clash.yaml"
expect "$(grep -c "path: \"${WS_PATH}\"" "${WORK}/clash.yaml")" 1 "proxyctl clash -o writes config"

echo "--- tunnelling through mihomo with the generated config"
arch=$(detect_arch)
murl=$(curl -fsSL https://api.github.com/repos/MetaCubeX/mihomo/releases/latest \
  | jq -r --arg re "^mihomo-linux-${arch}-v[0-9.]+\\.gz$" '.assets[] | select(.name | test($re)) | .browser_download_url' | head -n1)
[[ -n "$murl" ]] || fail "could not find a mihomo release asset"
curl -fsSL "$murl" | gunzip >"${WORK}/mihomo" && chmod +x "${WORK}/mihomo"
# Test-only tweaks: internal CA is untrusted, and skip any geodata downloads.
sed -e 's/^    tls: true$/    tls: true\n    skip-cert-verify: true/' \
    -e 's/^mixed-port: 7890$/mixed-port: 17890/' \
    "${WORK}/clash.yaml" >"${WORK}/clash-test.yaml"
mkdir -p "${WORK}/mihomo-home"
"${WORK}/mihomo" -d "${WORK}/mihomo-home" -f "${WORK}/clash-test.yaml" >"${WORK}/mihomo.log" 2>&1 & PIDS+=($!)
for _ in $(seq 1 20); do ss -ltnH 'sport = :17890' | grep -q . && break; sleep 0.5; done

code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -x http://127.0.0.1:17890 \
  https://www.gstatic.com/generate_204 || true)
if [[ $code == 204 ]]; then
  pass "HTTPS request through mihomo → vmess+ws+tls → sing-box → 204"
else
  echo "--- mihomo.log";   tail -n 30 "${WORK}/mihomo.log"
  echo "--- sing-box.log"; tail -n 30 "${WORK}/sing-box.log"
  fail "proxied request → ${code}"
fi

# Prove the traffic really went through sing-box: stop it and the proxy must fail.
kill "${PIDS[0]}"; wait "${PIDS[0]}" 2>/dev/null || true
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 -x http://127.0.0.1:17890 \
  https://www.gstatic.com/generate_204 || true)
if [[ $code != 204 ]]; then pass "with sing-box stopped the proxy fails (${code})"; else fail "traffic bypassed sing-box"; fi

echo
pass "all dry-run checks"
