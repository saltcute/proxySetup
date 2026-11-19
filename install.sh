#!/usr/bin/env bash
# install.sh — deploy sing-box VMess+WS behind Caddy TLS on Debian 13.
#
#   sudo ./install.sh -d proxy.example.com [-e you@example.com] [options]
#
# Idempotent: re-running keeps the existing UUID / WS path / port unless --regen.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

usage() {
  cat <<EOF
Usage: sudo $0 -d DOMAIN [options]

Options:
  -d, --domain DOMAIN        Domain pointing at this server (required on first install)
  -e, --email EMAIL          Email for Let's Encrypt / ACME account (optional)
      --regen                Generate a new UUID, WS path and local port
      --singbox-version VER  Install a specific sing-box version (default: latest stable)
      --skip-dns-check       Do not verify that DOMAIN resolves to this server
  -h, --help                 Show this help
EOF
}

ARG_DOMAIN="" ARG_EMAIL="" REGEN=0 SB_VERSION="" SKIP_DNS=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -d | --domain) ARG_DOMAIN="${2:?missing value for $1}"; shift 2 ;;
    -e | --email) ARG_EMAIL="${2:?missing value for $1}"; shift 2 ;;
    --regen) REGEN=1; shift ;;
    --singbox-version) SB_VERSION="${2:?missing value for $1}"; shift 2 ;;
    --skip-dns-check) SKIP_DNS=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done

# ---------------------------------------------------------------------------
preflight() {
  require_root
  [[ -r /etc/os-release ]] || die "cannot read /etc/os-release"
  # shellcheck source=/dev/null
  . /etc/os-release
  [[ "${ID:-}" == debian ]] || die "this installer targets Debian (found: ${ID:-unknown})"
  [[ "${VERSION_CODENAME:-}" == trixie ]] \
    || warn "tested on Debian 13 (trixie); found ${VERSION_CODENAME:-unknown} — continuing"
  detect_arch >/dev/null
  command -v systemctl >/dev/null 2>&1 || die "systemd is required"
}

install_base_packages() {
  log "Installing base packages"
  apt-get update -q >/dev/null
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q \
    curl ca-certificates jq tar gnupg openssl iproute2 \
    debian-keyring debian-archive-keyring apt-transport-https >/dev/null
}

resolve_settings() {
  # Load previous state (if any) so re-runs keep secrets.
  if [[ -r "$STATE_FILE" ]]; then
    # shellcheck source=/dev/null
    source "$STATE_FILE"
    log "Found existing install for ${DOMAIN:-?}"
  fi
  DOMAIN="${ARG_DOMAIN:-${DOMAIN:-}}"
  EMAIL="${ARG_EMAIL:-${EMAIL:-}}"
  [[ -n "$DOMAIN" ]] || { usage >&2; die "--domain is required"; }
  DOMAIN="${DOMAIN,,}"
  [[ "$DOMAIN" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]] || die "invalid domain: $DOMAIN"
  if [[ -n "$EMAIL" && ! "$EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+$ ]]; then
    die "invalid email: $EMAIL"
  fi
}

check_dns() {
  [[ $SKIP_DNS -eq 1 ]] && { warn "skipping DNS check"; return 0; }
  log "Checking that ${DOMAIN} resolves to this server"
  local resolved pub4 pub6 ip
  resolved=$(getent ahosts "$DOMAIN" | awk '{print $1}' | sort -u || true)
  [[ -n "$resolved" ]] || die "${DOMAIN} does not resolve. Create an A/AAAA record first (or --skip-dns-check)."
  pub4=$(curl -4 -fsS --max-time 6 https://api.ipify.org 2>/dev/null || true)
  pub6=$(curl -6 -fsS --max-time 6 https://api64.ipify.org 2>/dev/null || true)
  for ip in $resolved; do
    if [[ "$ip" == "$pub4" || ( -n "$pub6" && "$ip" == "$pub6" ) ]]; then
      log "DNS OK: ${DOMAIN} -> ${ip}"
      return 0
    fi
  done
  die "${DOMAIN} resolves to [$(echo "$resolved" | xargs)] but this server is [${pub4:-?} ${pub6:-}].
       Fix the DNS record (disable CDN proxying while issuing certs) or pass --skip-dns-check."
}

check_ports() {
  local port line
  for port in 80 443; do
    line=$(ss -ltnpH "sport = :${port}" 2>/dev/null || true)
    if [[ -n "$line" && "$line" != *'"caddy"'* ]]; then
      die "port ${port} is already in use by another process:
$line"
    fi
  done
}

open_firewall() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    log "Opening 80/tcp and 443/tcp in ufw"
    ufw allow 80/tcp >/dev/null
    ufw allow 443/tcp >/dev/null
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    log "Opening http/https in firewalld"
    firewall-cmd --permanent --add-service=http --add-service=https >/dev/null
    firewall-cmd --reload >/dev/null
  fi
}

ensure_secrets() {
  if [[ $REGEN -eq 1 || -z "${UUID:-}" || -z "${WS_PATH:-}" || -z "${LOCAL_PORT:-}" ]]; then
    [[ $REGEN -eq 1 ]] && log "Regenerating UUID, WS path and local port"
    UUID=$(random_uuid)
    WS_PATH=$(random_ws_path)
    LOCAL_PORT=$(random_free_port)
  fi
  INSTALLED_AT="${INSTALLED_AT:-$(date -u +%FT%TZ)}"
  save_state
}

install_web_root() {
  install -d -m 755 "$WEB_ROOT"
  install -m 644 "${SCRIPT_DIR}/www/index.html" "${WEB_ROOT}/index.html"
}

install_cli() {
  install -d -m 755 "$LIB_DIR"
  install -m 644 "${SCRIPT_DIR}/lib/common.sh" "${LIB_DIR}/common.sh"
  install -m 755 "${SCRIPT_DIR}/proxyctl" "$BIN_PATH"
}

start_services() {
  log "Starting services"
  systemctl daemon-reload
  systemctl enable sing-box caddy >/dev/null 2>&1
  reload_services
}

wait_for_tls() {
  log "Waiting for TLS certificate for ${DOMAIN} (up to ~90s)"
  local _
  for _ in $(seq 1 30); do
    if curl -fsS -o /dev/null --max-time 5 "https://${DOMAIN}/"; then
      log "HTTPS is up"
      return 0
    fi
    sleep 3
  done
  warn "HTTPS not reachable yet — check 'proxyctl logs caddy'"
}

# ---------------------------------------------------------------------------
main() {
  preflight
  resolve_settings
  install_base_packages
  check_dns
  check_ports
  open_firewall

  if [[ -n "$SB_VERSION" ]] || ! command -v sing-box >/dev/null 2>&1; then
    install_singbox "$SB_VERSION"
  else
    SINGBOX_VERSION=$(sing-box version | awk 'NR==1{print $3}')
    log "sing-box ${SINGBOX_VERSION} already installed (use 'proxyctl update' to upgrade)"
  fi
  install_caddy

  ensure_secrets
  install_web_root
  log "Writing ${SINGBOX_CONF}"
  write_singbox_config
  log "Writing ${CADDYFILE}"
  write_caddyfile
  install_cli
  start_services
  wait_for_tls

  echo
  "$BIN_PATH" status || true
  echo
  "$BIN_PATH" info
  echo
  printf '%sDone.%s Get a Clash/Mihomo config with:  %ssudo proxyctl clash -o clash.yaml%s\n' \
    "$C_GRN" "$C_RST" "$C_BLD" "$C_RST"
}

main "$@"
