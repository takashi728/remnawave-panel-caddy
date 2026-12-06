#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Error: Please run this script as root (e.g. sudo $0)." >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
RUNTIME_DIR="/opt/remnawave-subpage"

COMPOSE_SRC="${PROJECT_DIR}/docker/subpage/docker-compose.yml"
ENV_EXAMPLE_SRC="${PROJECT_DIR}/docker/subpage/.env.example"
CADDY_TEMPLATE_SRC="${PROJECT_DIR}/caddy/Caddyfile.subpage.template"
STATUS_SCRIPT_SRC="${SCRIPT_DIR}/subpage-status.sh"
UNINSTALL_SCRIPT_SRC="${SCRIPT_DIR}/uninstall-subpage.sh"

validate_email() {
  [[ "$1" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]
}

validate_domain() {
  [[ "$1" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,}$ ]]
}

validate_url() {
  [[ "$1" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/.*)?$ ]]
}

validate_sub_prefix() {
  [[ -z "$1" || "$1" =~ ^[A-Za-z0-9._/-]+$ ]]
}

escape_sed_replacement() {
  printf '%s' "$1" | sed -e 's/[\/&|]/\\&/g'
}

check_os() {
  if [[ ! -r /etc/os-release ]]; then
    echo "Error: Cannot detect OS (/etc/os-release not found)." >&2
    exit 1
  fi

  # shellcheck disable=SC1091
  source /etc/os-release
  local os_id="${ID:-}"
  local ver_id="${VERSION_ID:-0}"
  local major_ver="${ver_id%%.*}"

  case "${os_id}" in
    ubuntu)
      if (( major_ver < 22 )); then
        echo "Error: Ubuntu 22.04+ is required (detected Ubuntu ${ver_id})." >&2
        exit 1
      fi
      ;;
    debian)
      if (( major_ver < 11 )); then
        echo "Error: Debian 11+ is required (detected Debian ${ver_id})." >&2
        exit 1
      fi
      ;;
    *)
      echo "Error: Unsupported OS '${os_id}'. Ubuntu 22.04+ or Debian 11+ is required." >&2
      exit 1
      ;;
  esac
}

verify_repo_files() {
  local f
  for f in "${COMPOSE_SRC}" "${ENV_EXAMPLE_SRC}" "${CADDY_TEMPLATE_SRC}"; do
    if [[ ! -f "${f}" ]]; then
      echo "Error: Required repository file not found: ${f}" >&2
      exit 1
    fi
  done
}

install_docker() {
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    echo "Docker and Docker Compose plugin are already installed."
    return 0
  fi

  # shellcheck disable=SC1091
  source /etc/os-release
  local distro="${ID}"
  local codename="${VERSION_CODENAME:-}"

  if [[ -z "${codename}" ]]; then
    echo "Error: Could not determine OS codename for Docker repository." >&2
    exit 1
  fi

  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL "https://download.docker.com/linux/${distro}/gpg" -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc

  cat > /etc/apt/sources.list.d/docker.list <<EOF
deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${distro} ${codename} stable
EOF

  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    docker-ce \
    docker-ce-cli \
    containerd.io \
    docker-buildx-plugin \
    docker-compose-plugin

  systemctl enable --now docker
}

echo "=== Remnawave Subscription Page (Caddy) Installer ==="
check_os
verify_repo_files

echo "[1/8] Collecting configuration..."
while true; do
  read -r -p "Let's Encrypt email (e.g. admin@example.com): " EMAIL
  EMAIL="${EMAIL//[[:space:]]/}"
  if validate_email "${EMAIL}"; then
    break
  fi
  echo "Invalid email format. Please try again."
done

while true; do
  read -r -p "Subscription domain (e.g. sub.example.com): " SUB_DOMAIN
  SUB_DOMAIN="${SUB_DOMAIN//[[:space:]]/}"
  if validate_domain "${SUB_DOMAIN}"; then
    break
  fi
  echo "Invalid domain format. Please enter a valid FQDN (e.g. sub.example.com)."
done

while true; do
  read -r -p "Remnawave Panel URL (e.g. https://panel.example.com): " REMNAWAVE_PANEL_URL
  REMNAWAVE_PANEL_URL="${REMNAWAVE_PANEL_URL//[[:space:]]/}"
  REMNAWAVE_PANEL_URL="${REMNAWAVE_PANEL_URL%/}"
  if validate_url "${REMNAWAVE_PANEL_URL}"; then
    break
  fi
  echo "Invalid Panel URL. Must start with https:// or http://."
done

while true; do
  read -r -s -p "Remnawave API Token: " REMNAWAVE_API_TOKEN
  echo ""
  if [[ -n "${REMNAWAVE_API_TOKEN}" && "${REMNAWAVE_API_TOKEN}" != "replace-with-panel-api-token" ]]; then
    break
  fi
  echo "API token cannot be empty or the default placeholder. Please try again."
done

while true; do
  read -r -p "Custom subscription path prefix (optional, press Enter to leave empty): " CUSTOM_SUB_PREFIX
  CUSTOM_SUB_PREFIX="${CUSTOM_SUB_PREFIX//[[:space:]]/}"
  if validate_sub_prefix "${CUSTOM_SUB_PREFIX}"; then
    break
  fi
  echo "Invalid prefix. Use only letters, numbers, '.', '_', '-', or '/'."
done

echo "[2/8] Installing system prerequisites..."
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
  ca-certificates \
  curl \
  gnupg \
  iproute2 \
  ufw

echo "[3/8] Installing Docker & Docker Compose plugin..."
install_docker

echo "[4/8] Preparing runtime directory (${RUNTIME_DIR})..."
mkdir -p "${RUNTIME_DIR}/caddy" "${RUNTIME_DIR}/caddy_data" "${RUNTIME_DIR}/caddy_config"
cp -f "${COMPOSE_SRC}" "${RUNTIME_DIR}/docker-compose.yml"
cp -f "${ENV_EXAMPLE_SRC}" "${RUNTIME_DIR}/.env.example"
cp -f "${CADDY_TEMPLATE_SRC}" "${RUNTIME_DIR}/caddy/Caddyfile.subpage.template"

if [[ -f "${STATUS_SCRIPT_SRC}" ]]; then
  install -m 0755 "${STATUS_SCRIPT_SRC}" "${RUNTIME_DIR}/subpage-status.sh"
fi
if [[ -f "${UNINSTALL_SCRIPT_SRC}" ]]; then
  install -m 0755 "${UNINSTALL_SCRIPT_SRC}" "${RUNTIME_DIR}/uninstall-subpage.sh"
fi

echo "[5/8] Rendering Caddyfile..."
ESCAPED_EMAIL="$(escape_sed_replacement "${EMAIL}")"
ESCAPED_SUB_DOMAIN="$(escape_sed_replacement "${SUB_DOMAIN}")"

sed \
  -e "s|{{EMAIL}}|${ESCAPED_EMAIL}|g" \
  -e "s|{{SUB_DOMAIN}}|${ESCAPED_SUB_DOMAIN}|g" \
  "${CADDY_TEMPLATE_SRC}" > "${RUNTIME_DIR}/caddy/Caddyfile"
chmod 0644 "${RUNTIME_DIR}/caddy/Caddyfile"

echo "[6/8] Writing ${RUNTIME_DIR}/.env with 0600 permissions..."
(
  umask 077
  touch "${RUNTIME_DIR}/.env"
  chmod 0600 "${RUNTIME_DIR}/.env"
  cat > "${RUNTIME_DIR}/.env" <<EOF
APP_PORT=3010
REMNAWAVE_PANEL_URL=${REMNAWAVE_PANEL_URL}
REMNAWAVE_API_TOKEN=${REMNAWAVE_API_TOKEN}
TRUST_PROXY=1
CUSTOM_SUB_PREFIX=${CUSTOM_SUB_PREFIX}
META_TITLE=Subscription
META_DESCRIPTION=Manage your subscription
SUB_DOMAIN=${SUB_DOMAIN}
EMAIL=${EMAIL}
EOF
)

echo "[7/8] Configuring UFW firewall (22/tcp, 80/tcp, 443/tcp)..."
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow 22/tcp comment 'SSH' >/dev/null
ufw allow 80/tcp comment 'HTTP (ACME)' >/dev/null
ufw allow 443/tcp comment 'HTTPS (Subpage)' >/dev/null
ufw --force enable >/dev/null

echo "[8/8] Starting Subscription Page stack..."
cd "${RUNTIME_DIR}"
docker compose pull
docker compose up -d

echo ""
echo "=== Installation Complete ==="
echo "Runtime directory : ${RUNTIME_DIR}"
echo "Subscription URL  : https://${SUB_DOMAIN}"
echo "Panel URL         : ${REMNAWAVE_PANEL_URL}"
echo ""
echo "Next steps:"
echo "  1. Ensure DNS A/AAAA for ${SUB_DOMAIN} points to this VPS."
echo "  2. In your WAF Access policy for the panel, allow this VPS IP on /api/*."
echo "  3. Check health & status: sudo ${RUNTIME_DIR}/subpage-status.sh"
echo "  4. View logs: cd ${RUNTIME_DIR} && docker compose logs -f"
