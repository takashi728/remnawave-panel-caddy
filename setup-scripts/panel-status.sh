#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
	echo "ERROR: This script must be run as root (use sudo)." >&2
	exit 1
fi

RUNTIME_DIR="/opt/remnawave-panel"
ENV_FILE="${RUNTIME_DIR}/.env"
COMPOSE_FILE="${RUNTIME_DIR}/docker-compose.yml"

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

echo "=== Remnawave Panel Status (${RUNTIME_DIR}) ==="

echo "[1/7] Checking .env file and permissions..."
if [[ -f "${ENV_FILE}" ]]; then
	ENV_PERMS="$(stat -c '%a' "${ENV_FILE}")"
	if [[ "${ENV_PERMS}" == "600" ]]; then
		echo "  .env permissions : ${ENV_PERMS} (OK)"
	else
		echo "  .env permissions : ${ENV_PERMS} (WARNING: expected 600 — run: chmod 0600 ${ENV_FILE})"
	fi
else
	echo "  ERROR: ${ENV_FILE} not found." >&2
	exit 1
fi

echo "[2/7] Reading configured domains and WAF secret status..."
PANEL_DOMAIN="$(get_env_value PANEL_DOMAIN)"
FRONT_END_DOMAIN="$(get_env_value FRONT_END_DOMAIN)"
SUB_PUBLIC_DOMAIN="$(get_env_value SUB_PUBLIC_DOMAIN)"
LE_EMAIL="$(get_env_value EMAIL)"
METRICS_PORT="$(get_env_value METRICS_PORT)"
METRICS_PORT="${METRICS_PORT:-3001}"
WAF_ORIGIN_SECRET="$(get_env_value WAF_ORIGIN_SECRET)"

echo "  PANEL_DOMAIN      : ${PANEL_DOMAIN:-<unset>}"
echo "  FRONT_END_DOMAIN  : ${FRONT_END_DOMAIN:-<unset>}"
echo "  SUB_PUBLIC_DOMAIN : ${SUB_PUBLIC_DOMAIN:-<unset>}"
echo "  EMAIL             : ${LE_EMAIL:-<unset>}"

if [[ -n "${WAF_ORIGIN_SECRET}" ]]; then
	SECRET_LEN="${#WAF_ORIGIN_SECRET}"
	if [[ "${SECRET_LEN}" -ge 8 ]]; then
		MASKED="${WAF_ORIGIN_SECRET:0:4}...${WAF_ORIGIN_SECRET: -4} (${SECRET_LEN} chars)"
	else
		MASKED="*** (${SECRET_LEN} chars)"
	fi
	echo "  WAF_ORIGIN_SECRET : configured (${MASKED})"
else
	echo "  WAF_ORIGIN_SECRET : NOT SET (WARNING)"
fi

echo "[3/7] Checking Docker containers..."
if [[ -f "${COMPOSE_FILE}" ]]; then
	docker compose -f "${COMPOSE_FILE}" ps
else
	echo "  WARNING: ${COMPOSE_FILE} not found."
fi

echo "[4/7] Checking listening ports (80|443|3000|3001|6767)..."
ss -tulnp | grep -E ':(80|443|3000|3001|6767)\b' || echo "  (no matching listeners found)"

echo "[5/7] Checking backend health endpoint (http://127.0.0.1:${METRICS_PORT}/health)..."
if HEALTH_RESP="$(curl -fsS --max-time 5 "http://127.0.0.1:${METRICS_PORT}/health" 2>&1)"; then
	echo "  Health check : OK (${HEALTH_RESP})"
else
	echo "  Health check : FAILED (${HEALTH_RESP})"
fi

echo "[6/7] Checking Caddy TLS certificates..."
CERT_DIR="${RUNTIME_DIR}/caddy_data/caddy/certificates"
if [[ -d "${CERT_DIR}" ]]; then
	FOUND_CERTS=0
	while IFS= read -r -d '' cert_file; do
		FOUND_CERTS=1
		echo "  Cert: ${cert_file}"
		openssl x509 -in "${cert_file}" -noout -subject -dates | sed 's/^/    /'
	done < <(find "${CERT_DIR}" -type f -name '*.crt' -print0 2>/dev/null)
	if [[ "${FOUND_CERTS}" -eq 0 ]]; then
		echo "  (no certificate .crt files found yet)"
	fi
else
	echo "  (certificate directory ${CERT_DIR} does not exist yet)"
fi

echo "[7/7] Checking UFW firewall status..."
if command -v ufw >/dev/null 2>&1; then
	ufw status verbose
else
	echo "  ufw is not installed."
fi
