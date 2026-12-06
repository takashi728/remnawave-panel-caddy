#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
	echo "ERROR: This script must be run as root (use sudo)." >&2
	exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
RUNTIME_DIR="/opt/remnawave-panel"

validate_email() {
	local email="$1"
	[[ "${email}" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]
}

validate_domain() {
	local domain="$1"
	[[ "${domain}" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]
}

escape_sed_replacement() {
	printf '%s' "$1" | sed -e 's/[\/&|]/\\&/g'
}

check_os() {
	if [[ -r /etc/os-release ]]; then
		# shellcheck disable=SC1091
		source /etc/os-release
		case "${ID:-}" in
			ubuntu)
				if [[ -n "${VERSION_ID:-}" ]] && dpkg --compare-versions "${VERSION_ID}" lt "22.04"; then
					echo "WARNING: Ubuntu ${VERSION_ID} detected; Ubuntu 22.04+ is recommended." >&2
				fi
				;;
			debian)
				if [[ -n "${VERSION_ID:-}" ]] && dpkg --compare-versions "${VERSION_ID}" lt "11"; then
					echo "WARNING: Debian ${VERSION_ID} detected; Debian 11+ is recommended." >&2
				fi
				;;
			*)
				echo "WARNING: Unsupported OS (${ID:-unknown}); proceeding assuming Debian/Ubuntu-compatible apt." >&2
				;;
		esac
	fi
}

install_docker_if_missing() {
	if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
		echo "Docker and Docker Compose plugin are already installed."
		return 0
	fi

	echo "Installing Docker Engine and Docker Compose plugin..."
	apt-get update -qq
	apt-get install -y -qq ca-certificates curl gnupg lsb-release

	install -m 0755 -d /etc/apt/keyrings
	# shellcheck disable=SC1091
	source /etc/os-release
	local distro_id="${ID}"
	local codename="${VERSION_CODENAME}"

	if [[ ! -f /etc/apt/keyrings/docker.asc ]]; then
		curl -fsSL "https://download.docker.com/linux/${distro_id}/gpg" -o /etc/apt/keyrings/docker.asc
		chmod a+r /etc/apt/keyrings/docker.asc
	fi

	cat > /etc/apt/sources.list.d/docker.list <<EOF
deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${distro_id} ${codename} stable
EOF

	apt-get update -qq
	apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
	systemctl enable --now docker
}

echo "=== Remnawave Panel + Caddy Installer ==="

echo "[1/8] Checking OS and installing base dependencies..."
check_os
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq ca-certificates curl openssl ufw
install_docker_if_missing

if [[ ! -f "${PROJECT_DIR}/docker/panel/docker-compose.yml" ]]; then
	echo "ERROR: Missing ${PROJECT_DIR}/docker/panel/docker-compose.yml" >&2
	exit 1
fi
if [[ ! -f "${PROJECT_DIR}/caddy/Caddyfile.panel.template" ]]; then
	echo "ERROR: Missing ${PROJECT_DIR}/caddy/Caddyfile.panel.template" >&2
	exit 1
fi

echo "[2/8] Collecting panel configuration..."
while true; do
	read -r -p "Let's Encrypt email (e.g. admin@example.com): " LE_EMAIL
	if validate_email "${LE_EMAIL}"; then
		break
	fi
	echo "Invalid email format. Please try again."
done

while true; do
	read -r -p "Panel domain (e.g. panel.example.com): " PANEL_DOMAIN
	if validate_domain "${PANEL_DOMAIN}"; then
		break
	fi
	echo "Invalid domain format (do not include https:// or paths). Please try again."
done

while true; do
	read -r -p "Subscription public domain (e.g. sub.example.com): " SUB_PUBLIC_DOMAIN
	if validate_domain "${SUB_PUBLIC_DOMAIN}"; then
		break
	fi
	echo "Invalid domain format (do not include https:// or paths). Please try again."
done

read -r -p "Caddy TLS mode [1=HTTP-01 (default), 2=DNS-01 (Cloudflare)]: " TLS_MODE
TLS_MODE="${TLS_MODE:-1}"
CF_API_TOKEN=""
if [[ "${TLS_MODE}" == "2" ]]; then
	read -r -s -p "Cloudflare API token (Zone:DNS:Edit): " CF_API_TOKEN
	echo ""
	if [[ -z "${CF_API_TOKEN}" ]]; then
		echo "ERROR: CF_API_TOKEN is required for DNS-01 mode." >&2
		exit 1
	fi
fi

read -r -p "Lock UFW ports to Cloudflare WAF IPs now? [y/N]: " LOCK_WAF_UFW
LOCK_WAF_UFW="${LOCK_WAF_UFW:-N}"

if [[ -f "${RUNTIME_DIR}/.env" ]]; then
	echo "WARNING: Existing ${RUNTIME_DIR}/.env detected."
	read -r -p "Overwrite existing .env and regenerate secrets? [y/N]: " OVERWRITE_ENV
	OVERWRITE_ENV="${OVERWRITE_ENV:-N}"
	if [[ ! "${OVERWRITE_ENV}" =~ ^[Yy]$ ]]; then
		echo "Aborted to preserve existing ${RUNTIME_DIR}/.env."
		exit 1
	fi
fi

echo "[3/8] Generating cryptographic secrets..."
APP_PORT="3000"
METRICS_PORT="3001"
POSTGRES_USER="postgres"
POSTGRES_DB="postgres"
POSTGRES_PASSWORD="$(openssl rand -hex 24)"
APP_SECRET="$(openssl rand -hex 32)"
WAF_ORIGIN_SECRET="$(openssl rand -hex 24)"
METRICS_PASS="$(openssl rand -hex 24)"
WEBHOOK_SECRET_HEADER="$(openssl rand -hex 32)"

echo "[4/8] Preparing runtime directory ${RUNTIME_DIR}..."
mkdir -p "${RUNTIME_DIR}/caddy" "${RUNTIME_DIR}/caddy_data" "${RUNTIME_DIR}/caddy_config" "${RUNTIME_DIR}/backups"
chmod 0700 "${RUNTIME_DIR}/backups"

cp "${PROJECT_DIR}/docker/panel/docker-compose.yml" "${RUNTIME_DIR}/docker-compose.yml"
if [[ -f "${PROJECT_DIR}/docker/panel/.env.example" ]]; then
	cp "${PROJECT_DIR}/docker/panel/.env.example" "${RUNTIME_DIR}/.env.example"
fi
cp "${PROJECT_DIR}/caddy/Caddyfile.panel.template" "${RUNTIME_DIR}/caddy/Caddyfile.panel.template"
if [[ -f "${PROJECT_DIR}/caddy/Caddyfile.panel.dns01.template" ]]; then
	cp "${PROJECT_DIR}/caddy/Caddyfile.panel.dns01.template" "${RUNTIME_DIR}/caddy/Caddyfile.panel.dns01.template"
fi

for helper in panel-status.sh backup-panel-db.sh uninstall-panel.sh sync-waf-ufw.sh; do
	if [[ -f "${SCRIPT_DIR}/${helper}" ]]; then
		install -m 0755 "${SCRIPT_DIR}/${helper}" "${RUNTIME_DIR}/${helper}"
	fi
done

echo "[5/8] Rendering Caddyfile..."
ESC_EMAIL="$(escape_sed_replacement "${LE_EMAIL}")"
ESC_PANEL_DOMAIN="$(escape_sed_replacement "${PANEL_DOMAIN}")"
ESC_WAF_SECRET="$(escape_sed_replacement "${WAF_ORIGIN_SECRET}")"

if [[ "${TLS_MODE}" == "2" ]]; then
	SELECTED_TEMPLATE="${RUNTIME_DIR}/caddy/Caddyfile.panel.dns01.template"
else
	SELECTED_TEMPLATE="${RUNTIME_DIR}/caddy/Caddyfile.panel.template"
fi

sed \
	-e "s|{{EMAIL}}|${ESC_EMAIL}|g" \
	-e "s|{{PANEL_DOMAIN}}|${ESC_PANEL_DOMAIN}|g" \
	-e "s|{{WAF_ORIGIN_SECRET}}|${ESC_WAF_SECRET}|g" \
	"${SELECTED_TEMPLATE}" > "${RUNTIME_DIR}/caddy/Caddyfile"
chmod 0640 "${RUNTIME_DIR}/caddy/Caddyfile"

echo "[6/8] Writing ${RUNTIME_DIR}/.env with 0600 permissions..."
(
	umask 077
	touch "${RUNTIME_DIR}/.env"
	chmod 0600 "${RUNTIME_DIR}/.env"
	cat > "${RUNTIME_DIR}/.env" <<EOF
APP_PORT=${APP_PORT}
METRICS_PORT=${METRICS_PORT}
API_INSTANCES=1
APP_SECRET=${APP_SECRET}

METRICS_USER=admin
METRICS_PASS=${METRICS_PASS}

POSTGRES_USER=${POSTGRES_USER}
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
POSTGRES_DB=${POSTGRES_DB}
DATABASE_URL="postgresql://${POSTGRES_USER}:${POSTGRES_PASSWORD}@remnawave-db:5432/${POSTGRES_DB}"

REDIS_SOCKET=/var/run/valkey/valkey.sock

PANEL_DOMAIN=${PANEL_DOMAIN}
FRONT_END_DOMAIN=${PANEL_DOMAIN}
SUB_PUBLIC_DOMAIN=${SUB_PUBLIC_DOMAIN}

EMAIL=${LE_EMAIL}
WAF_ORIGIN_SECRET=${WAF_ORIGIN_SECRET}
CF_API_TOKEN=${CF_API_TOKEN}

IS_DOCS_ENABLED=false
SWAGGER_PATH=/docs
SCALAR_PATH=/scalar

WEBHOOK_ENABLED=false
WEBHOOK_URL=https://webhook.site/00000000-0000-0000-0000-000000000000
WEBHOOK_SECRET_HEADER=${WEBHOOK_SECRET_HEADER}

IS_TELEGRAM_NOTIFICATIONS_ENABLED=false
TELEGRAM_BOT_TOKEN=change_me
TELEGRAM_NOTIFY_USERS_CHAT_ID=change_me
TELEGRAM_NOTIFY_NODES_CHAT_ID=change_me
EOF
)

echo "[7/8] Configuring UFW firewall..."
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow 22/tcp comment 'SSH' >/dev/null

if [[ "${LOCK_WAF_UFW}" =~ ^[Yy]$ ]]; then
	ALLOW_80="1"
	[[ "${TLS_MODE}" == "2" ]] && ALLOW_80="0"
	if [[ -x "${RUNTIME_DIR}/sync-waf-ufw.sh" ]]; then
		ALLOW_PORT_80="${ALLOW_80}" "${RUNTIME_DIR}/sync-waf-ufw.sh"
	else
		echo "WARNING: sync-waf-ufw.sh not found in ${RUNTIME_DIR}." >&2
		ufw allow 443/tcp
		[[ "${ALLOW_80}" == "1" ]] && ufw allow 80/tcp
	fi
	ufw --force enable >/dev/null
else
	[[ "${TLS_MODE}" != "2" ]] && ufw allow 80/tcp
	ufw allow 443/tcp
	ufw --force enable >/dev/null
	echo "WARNING: HTTPS port 443 (and 80 in HTTP-01 mode) is currently open publicly."
	echo "WARNING: Lock it to Cloudflare WAF IPs with: sudo ${RUNTIME_DIR}/sync-waf-ufw.sh"
fi

echo "[8/8] Pulling images, starting stack, and waiting for backend health..."
docker compose -f "${RUNTIME_DIR}/docker-compose.yml" pull
docker compose -f "${RUNTIME_DIR}/docker-compose.yml" up -d

HEALTH_URL="http://127.0.0.1:${METRICS_PORT}/health"
HEALTH_OK=0
for attempt in $(seq 1 30); do
	if curl -fsS --max-time 3 "${HEALTH_URL}" >/dev/null 2>&1; then
		HEALTH_OK=1
		break
	fi
	if [[ "$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' remnawave 2>/dev/null || true)" == "healthy" ]]; then
		HEALTH_OK=1
		break
	fi
	echo "Waiting for Remnawave backend (${attempt}/30)..."
	sleep 2
done

if [[ "${HEALTH_OK}" -eq 1 ]]; then
	echo "Remnawave backend is healthy."
else
	echo "WARNING: Backend did not respond healthy at ${HEALTH_URL} within 60s." >&2
	echo "Check logs with: docker compose -f ${RUNTIME_DIR}/docker-compose.yml logs --tail=50 remnawave" >&2
fi

cat <<EOF

====================================================================
Remnawave Panel + Caddy installation complete!
====================================================================
Runtime directory : ${RUNTIME_DIR}
Panel URL         : https://${PANEL_DOMAIN}
Subscription URL  : https://${SUB_PUBLIC_DOMAIN}

REQUIRED Cloudflare WAF Transform Rule (Modify Request Header):
  Header Name  : X-Origin-Secret
  Header Value : ${WAF_ORIGIN_SECRET}

Next Steps:
  1. Point DNS for ${PANEL_DOMAIN} to this VPS IP (proxied through Cloudflare).
  2. In Cloudflare -> Rules -> Transform Rules -> Modify Request Header,
     set static header:
       X-Origin-Secret = ${WAF_ORIGIN_SECRET}
     for hostname eq "${PANEL_DOMAIN}".
  3. Set Cloudflare SSL/TLS mode to Full (Strict).
  4. Verify status : sudo ${RUNTIME_DIR}/panel-status.sh
  5. Create backup : sudo ${RUNTIME_DIR}/backup-panel-db.sh
====================================================================
EOF
