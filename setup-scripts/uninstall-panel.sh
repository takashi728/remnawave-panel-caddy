#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
	echo "ERROR: This script must be run as root (use sudo)." >&2
	exit 1
fi

RUNTIME_DIR="/opt/remnawave-panel"
COMPOSE_FILE="${RUNTIME_DIR}/docker-compose.yml"
PURGE_DATA="${PURGE_DATA:-0}"

echo "=== Remnawave Panel + Caddy Uninstaller ==="
echo "Runtime directory : ${RUNTIME_DIR}"
if [[ "${PURGE_DATA}" == "1" ]]; then
	echo "Mode              : PURGE_DATA=1 (DESTRUCTIVE — removes DB volume, .env, certs, and backups)"
else
	echo "Mode              : Standard (preserves remnawave-db-data volume, .env, and backups)"
fi
echo ""

if [[ "${PURGE_DATA}" == "1" ]]; then
	read -r -p "Type DELETE to permanently purge containers, database volume, .env, and all data: " CONFIRM
	if [[ "${CONFIRM}" != "DELETE" ]]; then
		echo "Aborted."
		exit 1
	fi
else
	read -r -p "Stop and uninstall Remnawave Panel containers and runtime config? [y/N]: " CONFIRM
	CONFIRM="${CONFIRM:-N}"
	if [[ ! "${CONFIRM}" =~ ^[Yy]$ ]]; then
		echo "Aborted."
		exit 1
	fi
fi

echo "[1/4] Stopping and removing Docker Compose stack..."
if [[ -f "${COMPOSE_FILE}" ]]; then
	if [[ "${PURGE_DATA}" == "1" ]]; then
		docker compose -f "${COMPOSE_FILE}" down -v --remove-orphans || true
	else
		docker compose -f "${COMPOSE_FILE}" down --remove-orphans || true
	fi
else
	echo "  No docker-compose.yml found at ${COMPOSE_FILE}; checking standalone containers..."
	docker rm -f remnawave-panel-caddy remnawave remnawave-redis remnawave-db 2>/dev/null || true
	docker network rm remnawave-network 2>/dev/null || true
fi

echo "[2/4] Cleaning up Docker volumes..."
if [[ "${PURGE_DATA}" == "1" ]]; then
	docker volume rm remnawave-db-data valkey-socket 2>/dev/null || true
	echo "  Removed Docker volumes (remnawave-db-data, valkey-socket)."
else
	docker volume rm valkey-socket 2>/dev/null || true
	echo "  Preserved Docker volume remnawave-db-data."
fi

echo "[3/4] Cleaning up ${RUNTIME_DIR}..."
if [[ -d "${RUNTIME_DIR}" ]]; then
	cd /tmp
	if [[ "${PURGE_DATA}" == "1" ]]; then
		rm -rf "${RUNTIME_DIR}"
		echo "  Removed ${RUNTIME_DIR} completely."
	else
		rm -rf \
			"${RUNTIME_DIR}/docker-compose.yml" \
			"${RUNTIME_DIR}/.env.example" \
			"${RUNTIME_DIR}/caddy" \
			"${RUNTIME_DIR}/caddy_data" \
			"${RUNTIME_DIR}/caddy_config" \
			"${RUNTIME_DIR}/panel-status.sh" \
			"${RUNTIME_DIR}/backup-panel-db.sh" \
			"${RUNTIME_DIR}/sync-waf-ufw.sh"
		echo "  Removed stack files and Caddy runtime directories."
		echo "  Preserved ${RUNTIME_DIR}/.env and ${RUNTIME_DIR}/backups (if present)."
	fi
else
	echo "  ${RUNTIME_DIR} does not exist; nothing to remove."
fi

echo "[4/4] Uninstall complete."
if [[ "${PURGE_DATA}" != "1" ]]; then
	echo "To also delete the PostgreSQL volume, .env, and backups, re-run with:"
	echo "  sudo PURGE_DATA=1 $0"
fi
echo "Note: UFW firewall rules were not modified. Review with: sudo ufw status numbered"
