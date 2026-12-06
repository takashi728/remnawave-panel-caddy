#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
errors=0

pass() {
  echo "PASS: $1"
}

fail() {
  echo "FAIL: $1" >&2
  errors=$((errors + 1))
}

# 1. Required files exist
for relpath in \
  .gitignore \
  README.md \
  docker/panel/docker-compose.yml \
  docker/panel/.env.example \
  docker/subpage/docker-compose.yml \
  docker/subpage/.env.example \
  caddy/Caddyfile.panel.template \
  caddy/Caddyfile.panel.dns01.template \
  caddy/Caddyfile.subpage.template; do
  if [[ -f "${ROOT_DIR}/${relpath}" ]]; then
    pass "exists ${relpath}"
  else
    fail "missing required file ${relpath}"
  fi
done

# 2. All setup-scripts/*.sh pass bash -n
shopt -s nullglob
scripts=("${ROOT_DIR}"/setup-scripts/*.sh)
shopt -u nullglob
if [[ ${#scripts[@]} -eq 0 ]]; then
  fail "no shell scripts found in setup-scripts/"
else
  for f in "${scripts[@]}"; do
    if bash -n "$f"; then
      pass "bash -n $(basename "$f")"
    else
      fail "bash -n $(basename "$f")"
    fi
  done
fi

# 3. docker/panel/docker-compose.yml pins versions, sets GODEBUG, and binds ports to 127.0.0.1
PANEL_COMPOSE="${ROOT_DIR}/docker/panel/docker-compose.yml"
for pattern_desc in \
  'image:[[:space:]]*postgres:18\.4|postgres:18.4' \
  'image:[[:space:]]*valkey/valkey:9-alpine|valkey/valkey:9-alpine' \
  'image:[[:space:]]*remnawave/backend:3\.4\.11|remnawave/backend:3.4.11' \
  'image:[[:space:]]*caddy:2\.11\.9|caddy:2.11.9' \
  'GODEBUG:[[:space:]]*"?multipathtcp=0"?|GODEBUG: "multipathtcp=0"' \
  '127\.0\.0\.1:([^[:space:]"'"'"']*:)?3000|127.0.0.1 binding for port 3000' \
  '127\.0\.0\.1:([^[:space:]"'"'"']*:)?3001|127.0.0.1 binding for port 3001' \
  '127\.0\.0\.1:([^[:space:]"'"'"']*:)?6767|127.0.0.1 binding for port 6767'; do
  pattern="${pattern_desc%%|*}"
  desc="${pattern_desc##*|}"
  if [[ -f "$PANEL_COMPOSE" ]] && grep -qE "$pattern" "$PANEL_COMPOSE"; then
    pass "panel docker-compose.yml includes ${desc}"
  else
    fail "panel docker-compose.yml missing ${desc}"
  fi
done

# 4. docker/subpage/docker-compose.yml pins versions, sets GODEBUG, and binds port 3010 to 127.0.0.1
SUBPAGE_COMPOSE="${ROOT_DIR}/docker/subpage/docker-compose.yml"
for pattern_desc in \
  'image:[[:space:]]*remnawave/subscription-page:8\.0\.0|remnawave/subscription-page:8.0.0' \
  'image:[[:space:]]*caddy:2\.11\.9|caddy:2.11.9' \
  'GODEBUG:[[:space:]]*"?multipathtcp=0"?|GODEBUG: "multipathtcp=0"' \
  '127\.0\.0\.1:([^[:space:]"'"'"']*:)?3010|127.0.0.1 binding for port 3010'; do
  pattern="${pattern_desc%%|*}"
  desc="${pattern_desc##*|}"
  if [[ -f "$SUBPAGE_COMPOSE" ]] && grep -qE "$pattern" "$SUBPAGE_COMPOSE"; then
    pass "subpage docker-compose.yml includes ${desc}"
  else
    fail "subpage docker-compose.yml missing ${desc}"
  fi
done

# 5. install-panel-caddy.sh and install-subpage-caddy.sh protect .env with chmod 0600
for script in install-panel-caddy.sh install-subpage-caddy.sh; do
  script_path="${ROOT_DIR}/setup-scripts/${script}"
  if [[ -f "$script_path" ]] && grep -qE 'chmod[[:space:]]+0600[[:space:]]+.*\.env' "$script_path"; then
    pass "${script} protects .env with chmod 0600"
  else
    fail "${script} missing chmod 0600 on .env"
  fi
done

# 6. Panel Caddyfile templates enforce X-Origin-Secret and abort
for tpl in Caddyfile.panel.template Caddyfile.panel.dns01.template; do
  tpl_path="${ROOT_DIR}/caddy/${tpl}"
  if [[ -f "$tpl_path" ]] && grep -qE 'X-Origin-Secret' "$tpl_path" && grep -qE '(^|[[:space:]])abort([[:space:]]|$)' "$tpl_path"; then
    pass "caddy/${tpl} enforces X-Origin-Secret with abort"
  else
    fail "caddy/${tpl} must enforce X-Origin-Secret and abort"
  fi
done

if [[ "$errors" -gt 0 ]]; then
  echo "Validation failed with ${errors} error(s)." >&2
  exit 1
fi

echo "All validation checks passed."
