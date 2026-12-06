#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Error: Please run this script as root (e.g. sudo $0)." >&2
  exit 1
fi

CF_IPV4_URL="https://www.cloudflare.com/ips-v4"
CF_IPV6_URL="https://www.cloudflare.com/ips-v6"
WAF_COMMENT="remnawave-waf"
ALLOW_PORT_80="${ALLOW_PORT_80:-1}"
SUBPAGE_IP="${SUBPAGE_IP:-}"

EXTRA_IPS=()

usage() {
  cat <<EOF
Usage: $0 [--extra-ip <ip-or-cidr>]...

Syncs UFW rules on the Panel VPS to allow HTTPS (443/tcp) — and optionally HTTP
(80/tcp) when ALLOW_PORT_80=1 — only from official Cloudflare IPv4/IPv6 ranges
plus any explicitly specified extra IPs.

Environment variables:
  ALLOW_PORT_80=1|0   Allow port 80/tcp for HTTP-01 ACME (default: 1; set 0 for DNS-01)
  SUBPAGE_IP=...      Optional extra IP/CIDR (comma or space separated) to allow

Options:
  --extra-ip <ip>     Allow an additional IPv4/IPv6 address or CIDR (repeatable)
  -h, --help          Show this help message
EOF
}

validate_ipv4_cidr() {
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/([0-9]|[1-2][0-9]|3[0-2]))?$ ]]
}

validate_ipv6_cidr() {
  [[ "$1" =~ ^[0-9a-fA-F:]+(/([0-9]|[1-9][0-9]|1[0-1][0-9]|12[0-8]))?$ ]] && [[ "$1" == *:* ]]
}

validate_ip_or_cidr() {
  validate_ipv4_cidr "$1" || validate_ipv6_cidr "$1"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --extra-ip)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "Error: --extra-ip requires a value." >&2
        exit 1
      fi
      EXTRA_IPS+=("$2")
      shift 2
      ;;
    --extra-ip=*)
      val="${1#*=}"
      if [[ -z "${val}" ]]; then
        echo "Error: --extra-ip requires a value." >&2
        exit 1
      fi
      EXTRA_IPS+=("${val}")
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: Unknown argument '$1'." >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ "${ALLOW_PORT_80}" != "0" && "${ALLOW_PORT_80}" != "1" ]]; then
  echo "Error: ALLOW_PORT_80 must be 0 or 1 (got '${ALLOW_PORT_80}')." >&2
  exit 1
fi

if [[ -n "${SUBPAGE_IP}" ]]; then
  IFS=', ' read -r -a env_ips <<< "${SUBPAGE_IP}"
  for ip in "${env_ips[@]}"; do
    [[ -n "${ip}" ]] && EXTRA_IPS+=("${ip}")
  done
fi

for ip in "${EXTRA_IPS[@]}"; do
  if ! validate_ip_or_cidr "${ip}"; then
    echo "Error: Invalid extra IP/CIDR '${ip}'." >&2
    exit 1
  fi
done

for cmd in curl ufw; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "Error: Required command '${cmd}' is not installed." >&2
    exit 1
  fi
done

echo "=== Remnawave Panel WAF UFW Sync ==="
echo "ALLOW_PORT_80 : ${ALLOW_PORT_80}"
echo "Extra IPs     : ${#EXTRA_IPS[@]}"
echo ""

echo "[1/5] Fetching official Cloudflare IPv4 and IPv6 ranges..."
CF_V4_RAW="$(curl -fsSL --max-time 15 "${CF_IPV4_URL}")"
CF_V6_RAW="$(curl -fsSL --max-time 15 "${CF_IPV6_URL}")"

CF_CIDRS=()
v4_count=0
v6_count=0

while IFS= read -r line; do
  line="${line//$'\r'/}"
  line="${line//[[:space:]]/}"
  [[ -z "${line}" ]] && continue
  if ! validate_ipv4_cidr "${line}"; then
    echo "Error: Unexpected non-IPv4 line from ${CF_IPV4_URL}: '${line}'" >&2
    exit 1
  fi
  CF_CIDRS+=("${line}")
  ((v4_count += 1))
done <<< "${CF_V4_RAW}"

while IFS= read -r line; do
  line="${line//$'\r'/}"
  line="${line//[[:space:]]/}"
  [[ -z "${line}" ]] && continue
  if ! validate_ipv6_cidr "${line}"; then
    echo "Error: Unexpected non-IPv6 line from ${CF_IPV6_URL}: '${line}'" >&2
    exit 1
  fi
  CF_CIDRS+=("${line}")
  ((v6_count += 1))
done <<< "${CF_V6_RAW}"

echo "[2/5] Validating downloaded CIDR lists..."
if (( v4_count == 0 || v6_count == 0 )); then
  echo "Error: Downloaded Cloudflare IP list is empty (IPv4=${v4_count}, IPv6=${v6_count}). Aborting without modifying UFW." >&2
  exit 1
fi
echo "Validated ${v4_count} IPv4 and ${v6_count} IPv6 Cloudflare CIDR ranges."

echo "[3/5] Removing previous '${WAF_COMMENT}' UFW rules (leaving SSH 22/tcp untouched)..."
mapfile -t OLD_RULE_NUMS < <(
  ufw status numbered \
    | grep -F "# ${WAF_COMMENT}" \
    | sed -n 's/^\[\s*\([0-9]\+\)\].*/\1/p' \
    | sort -rn
)

removed_count=0
for num in "${OLD_RULE_NUMS[@]}"; do
  [[ -z "${num}" ]] && continue
  ufw --force delete "${num}" >/dev/null
  ((removed_count += 1))
done
echo "Removed ${removed_count} old '${WAF_COMMENT}' rule(s)."

echo "[4/5] Adding updated Cloudflare and extra IP rules..."
ALL_ALLOWED=("${CF_CIDRS[@]}" "${EXTRA_IPS[@]}")
added_count=0

for cidr in "${ALL_ALLOWED[@]}"; do
  ufw allow proto tcp from "${cidr}" to any port 443 comment "${WAF_COMMENT}" >/dev/null
  ((added_count += 1))
  if [[ "${ALLOW_PORT_80}" == "1" ]]; then
    ufw allow proto tcp from "${cidr}" to any port 80 comment "${WAF_COMMENT}" >/dev/null
    ((added_count += 1))
  fi
done
echo "Added ${added_count} '${WAF_COMMENT}' rule(s)."

echo "[5/5] Reloading UFW and verifying status..."
ufw reload >/dev/null
ufw status numbered | head -n 40
echo ""
echo "WAF UFW sync complete. Total rules added: ${added_count}."
