#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Error: Please run this script as root (e.g. sudo $0)." >&2
  exit 1
fi

RUNTIME_DIR="/opt/remnawave-subpage"
PURGE_DATA="${PURGE_DATA:-0}"

echo "=== Remnawave Subscription Page Uninstaller ==="
echo "Runtime directory : ${RUNTIME_DIR}"
echo "PURGE_DATA        : ${PURGE_DATA}"
echo ""

if [[ "${PURGE_DATA}" == "1" ]]; then
  echo "WARNING: PURGE_DATA=1 is set. This will permanently delete ${RUNTIME_DIR},"
  echo "including .env, Caddy certificates (caddy_data), and configuration."
else
  echo "This will stop and remove the Docker containers while keeping ${RUNTIME_DIR}"
  echo "(.env, Caddyfile, and caddy_data). Set PURGE_DATA=1 to remove all files."
fi
echo ""

read -r -p "Proceed with uninstall? [y/N]: " CONFIRM
case "${CONFIRM}" in
  y|Y|yes|YES)
    ;;
  *)
    echo "Uninstall cancelled."
    exit 0
    ;;
esac

echo "[1/3] Stopping and removing Docker Compose stack..."
if [[ -f "${RUNTIME_DIR}/docker-compose.yml" ]] && command -v docker >/dev/null 2>&1; then
  cd "${RUNTIME_DIR}"
  if [[ "${PURGE_DATA}" == "1" ]]; then
    docker compose down -v --remove-orphans || true
  else
    docker compose down --remove-orphans || true
  fi
else
  echo "No compose file or Docker installation found at ${RUNTIME_DIR}; skipping."
fi

echo "[2/3] Cleaning up runtime files..."
if [[ "${PURGE_DATA}" == "1" ]]; then
  if [[ -d "${RUNTIME_DIR}" ]]; then
    cd /tmp
    rm -rf "${RUNTIME_DIR}"
    echo "Removed ${RUNTIME_DIR}."
  fi
else
  echo "Preserved ${RUNTIME_DIR} (re-run with PURGE_DATA=1 to delete all data)."
fi

echo "[3/3] Firewall note..."
echo "UFW rules (80/tcp, 443/tcp) were left untouched to avoid disrupting other services."
echo "If no longer needed, remove them manually with: ufw delete allow 80/tcp && ufw delete allow 443/tcp"
echo ""
echo "Uninstall complete."
