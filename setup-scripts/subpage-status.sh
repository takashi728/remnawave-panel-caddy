#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Error: Please run this script as root (e.g. sudo $0)." >&2
  exit 1
fi

RUNTIME_DIR="/opt/remnawave-subpage"
ENV_FILE="${RUNTIME_DIR}/.env"
COMPOSE_FILE="${RUNTIME_DIR}/docker-compose.yml"

get_env_value() {
  local key="$1"
  local file="$2"
  grep -E "^${key}=" "${file}" 2>/dev/null | head -n 1 | cut -d '=' -f 2- || true
}

echo "=== Remnawave Subscription Page Status ==="
echo "Runtime directory : ${RUNTIME_DIR}"
echo ""

echo "[1/5] Environment file & configuration"
if [[ -f "${ENV_FILE}" ]]; then
  ENV_PERMS="$(stat -c '%a' "${ENV_FILE}")"
  if [[ "${ENV_PERMS}" == "600" ]]; then
    echo "  .env permissions    : ${ENV_PERMS} (OK)"
  else
    echo "  .env permissions    : ${ENV_PERMS} (WARNING: expected 600)"
  fi

  APP_PORT="$(get_env_value "APP_PORT" "${ENV_FILE}")"
  APP_PORT="${APP_PORT:-3010}"
  SUB_DOMAIN="$(get_env_value "SUB_DOMAIN" "${ENV_FILE}")"
  REMNAWAVE_PANEL_URL="$(get_env_value "REMNAWAVE_PANEL_URL" "${ENV_FILE}")"
  REMNAWAVE_API_TOKEN="$(get_env_value "REMNAWAVE_API_TOKEN" "${ENV_FILE}")"
  CUSTOM_SUB_PREFIX="$(get_env_value "CUSTOM_SUB_PREFIX" "${ENV_FILE}")"

  if [[ -z "${REMNAWAVE_API_TOKEN}" ]]; then
    TOKEN_STATUS="missing"
  elif [[ "${REMNAWAVE_API_TOKEN}" == "replace-with-panel-api-token" ]]; then
    TOKEN_STATUS="placeholder (WARNING: replace with real token)"
  else
    TOKEN_STATUS="configured"
  fi

  echo "  SUB_DOMAIN          : ${SUB_DOMAIN:-<unset>}"
  echo "  REMNAWAVE_PANEL_URL : ${REMNAWAVE_PANEL_URL:-<unset>}"
  echo "  REMNAWAVE_API_TOKEN : ${TOKEN_STATUS}"
  echo "  CUSTOM_SUB_PREFIX   : ${CUSTOM_SUB_PREFIX:-<empty>}"
else
  APP_PORT="3010"
  echo "  .env file           : MISSING (${ENV_FILE})"
fi
echo ""

echo "[2/5] Running containers"
if [[ -f "${COMPOSE_FILE}" ]] && command -v docker >/dev/null 2>&1; then
  docker compose -f "${COMPOSE_FILE}" ps
else
  echo "  Docker or ${COMPOSE_FILE} not available."
fi
echo ""

echo "[3/5] Listening sockets (80, 443, ${APP_PORT})"
if command -v ss >/dev/null 2>&1; then
  ss -tulpn | grep -E ":(80|443|${APP_PORT})\b" || echo "  No matching listeners found."
else
  echo "  'ss' command not found."
fi
echo ""

echo "[4/5] Local health check (http://127.0.0.1:${APP_PORT})"
if command -v curl >/dev/null 2>&1; then
  HTTP_CODE="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${APP_PORT}" || echo "000")"
  if [[ "${HTTP_CODE}" != "000" ]]; then
    echo "  Local endpoint reachable (HTTP ${HTTP_CODE})"
  else
    echo "  Local endpoint unreachable (curl failed)"
  fi
else
  echo "  'curl' command not found."
fi
echo ""

echo "[5/5] UFW firewall status"
if command -v ufw >/dev/null 2>&1; then
  ufw status verbose
else
  echo "  UFW is not installed."
fi
