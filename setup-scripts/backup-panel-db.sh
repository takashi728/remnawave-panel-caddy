#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
	echo "ERROR: This script must be run as root (use sudo)." >&2
	exit 1
fi

RUNTIME_DIR="/opt/remnawave-panel"
ENV_FILE="${RUNTIME_DIR}/.env"
BACKUP_DIR="${RUNTIME_DIR}/backups"
TIMESTAMP="$(date -u +%Y%m%d-%H%M%S)"
ARCHIVE_PATH="${BACKUP_DIR}/remnawave-panel-backup-${TIMESTAMP}.tar.gz"

get_env_value() {
	local key="$1"
	local val
	val="$(grep -E "^${key}=" "${ENV_FILE}" | tail -n 1 | cut -d'=' -f2- || true)"
	val="${val#\"}"
	val="${val%\"}"
	val="${val#\'}"
	val="${val%\'}"
	printf '%s' "${val}"
}

STAGING_DIR=""
cleanup() {
	if [[ -n "${STAGING_DIR}" && -d "${STAGING_DIR}" ]]; then
		rm -rf "${STAGING_DIR}"
	fi
}
trap cleanup EXIT

echo "=== Remnawave Panel Database & Config Backup ==="

echo "[1/4] Verifying runtime environment and database container..."
if [[ ! -f "${ENV_FILE}" ]]; then
	echo "ERROR: ${ENV_FILE} not found." >&2
	exit 1
fi

if [[ "$(docker inspect -f '{{.State.Running}}' remnawave-db 2>/dev/null || true)" != "true" ]]; then
	echo "ERROR: Container remnawave-db is not running." >&2
	exit 1
fi

POSTGRES_USER="$(get_env_value POSTGRES_USER)"
POSTGRES_DB="$(get_env_value POSTGRES_DB)"
POSTGRES_USER="${POSTGRES_USER:-postgres}"
POSTGRES_DB="${POSTGRES_DB:-postgres}"

mkdir -p "${BACKUP_DIR}"
chmod 0700 "${BACKUP_DIR}"

echo "[2/4] Dumping PostgreSQL database (${POSTGRES_DB})..."
STAGING_DIR="$(umask 077; mktemp -d)"
SQL_DUMP="${STAGING_DIR}/remnawave-db-${TIMESTAMP}.sql"

(
	umask 077
	docker exec remnawave-db pg_dump \
		-U "${POSTGRES_USER}" \
		-d "${POSTGRES_DB}" \
		--clean \
		--if-exists \
		> "${SQL_DUMP}"
)

if [[ ! -s "${SQL_DUMP}" ]]; then
	echo "ERROR: PostgreSQL dump is empty." >&2
	exit 1
fi

echo "[3/4] Archiving database dump and .env with 0600 permissions..."
cp "${ENV_FILE}" "${STAGING_DIR}/.env"
chmod 0600 "${STAGING_DIR}/.env" "${SQL_DUMP}"

(
	umask 077
	tar -czf "${ARCHIVE_PATH}" -C "${STAGING_DIR}" "$(basename "${SQL_DUMP}")" ".env"
	chmod 0600 "${ARCHIVE_PATH}"
)

echo "[4/4] Backup complete."
ARCHIVE_SIZE="$(du -h "${ARCHIVE_PATH}" | awk '{print $1}')"
ARCHIVE_SHA256="$(sha256sum "${ARCHIVE_PATH}" | awk '{print $1}')"
echo "  File   : ${ARCHIVE_PATH}"
echo "  Size   : ${ARCHIVE_SIZE}"
echo "  SHA256 : ${ARCHIVE_SHA256}"
echo "  Perms  : $(stat -c '%a' "${ARCHIVE_PATH}")"
