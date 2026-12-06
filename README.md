# Remnawave Panel & Caddy Deployment

Deployment bundle for the Remnawave Panel and Subscription Page on Ubuntu 22.04+ and Debian 11+ (amd64/arm64), using a 2-VPS split and Caddy for automatic real TLS certificates.

## Architecture

The stack is split across two separate VPSes to isolate panel administration from public subscription traffic:

- **VPS 1 — Panel Management (`/opt/remnawave-panel`):** Runs `remnawave/backend:3.4.11`, `postgres:18.4`, `valkey/valkey:9-alpine`, and `caddy:2.11.9`. All backend and database ports (`3000`, `3001`, `6767`) are bound strictly to `127.0.0.1` so only Caddy can reach them.
- **VPS 2 — Subscription Page (`/opt/remnawave-subpage`):** Runs `remnawave/subscription-page:8.0.0` and `caddy:2.11.9` with port `3010` bound to `127.0.0.1`. Fetches subscription data from VPS 1 over HTTPS using an API token.

Caddy is used as the reverse proxy on both hosts because it issues and renews real Let's Encrypt certificates automatically (via HTTP-01 or DNS-01), enabling end-to-end TLS (**Full (strict)**) behind a WAF without manual Certbot hooks, and drops unauthorized origin traffic cleanly with `abort`.

## Requirements

- Ubuntu 22.04+ or Debian 11+ (amd64 or arm64)
- Root or `sudo` access
- Two fresh VPSes (VPS 1 for the Panel, VPS 2 for the Subscription Page)
- A domain managed behind a WAF / reverse proxy (e.g. Cloudflare)

## Installation

### VPS 1: Panel

Clone the repo and run the panel installer:

```bash
git clone https://github.com/takashi728/remnawave-panel-caddy.git
cd remnawave-panel-caddy
sudo bash setup-scripts/install-panel-caddy.sh
```

The installer will ask for:

- Email address for Let's Encrypt
- Panel domain (e.g. `panel.example.com`)
- Subscription page domain (e.g. `sub.example.com`)
- Caddy TLS mode (`1` for HTTP-01 using `caddy/Caddyfile.panel.template`, or `2` for DNS-01 using `caddy/Caddyfile.panel.dns01.template` with a Cloudflare API token)
- Whether to lock UFW to Cloudflare WAF IP ranges immediately (`y/N`)

Cryptographic secrets (`POSTGRES_PASSWORD`, `APP_SECRET`, `WAF_ORIGIN_SECRET`) are auto-generated. All runtime files are placed under `/opt/remnawave-panel`, with `/opt/remnawave-panel/.env` locked down to `0600`.

### VPS 2: Subscription Page

After the panel is up and you have created a Remnawave API token (**Settings → API Tokens**), clone the repo on VPS 2 and run the subscription page installer:

```bash
git clone https://github.com/takashi728/remnawave-panel-caddy.git
cd remnawave-panel-caddy
sudo bash setup-scripts/install-subpage-caddy.sh
```

The installer will ask for:

- Email address for Let's Encrypt
- Subscription domain (e.g. `sub.example.com`)
- Panel API URL (e.g. `https://panel.example.com`)
- Remnawave Panel API token
- Optional `CUSTOM_SUB_PREFIX`

All runtime files are placed under `/opt/remnawave-subpage`, with `/opt/remnawave-subpage/.env` locked down to `0600`.

## Securing the Panel Behind a WAF (No Real IP Leak)

Follow these steps in order so VPS 1's real IP is never exposed in DNS history or TLS certificate scans.

### 1. Fresh IP & DNS Hygiene

- Start from a fresh VPS 1 IP that has never been used in unproxied DNS records.
- Create your proxied (orange-cloud) `A`/`AAAA` record for the panel domain **before** booting the stack.
- Never point any unproxied record (`A`, `AAAA`, `MX`, `SPF`, or subdomain) at VPS 1's IP.

### 2. Choose Caddy Real TLS Mode

Set your WAF SSL/TLS encryption mode to **Full (strict)**, then pick one of two ACME modes during `install-panel-caddy.sh`:

- **Option A — HTTP-01 behind WAF (`caddy/Caddyfile.panel.template`):** Caddy obtains a real Let's Encrypt certificate over port `80` proxied through the WAF. Works out of the box with no DNS API credentials.
- **Option B — DNS-01 with Cloudflare token (`caddy/Caddyfile.panel.dns01.template`):** Caddy solves the ACME challenge via the Cloudflare API (`Zone:DNS:Edit`) using a Caddy image built with `github.com/caddy-dns/cloudflare`. Port `80` stays completely closed on VPS 1.

### 3. Lock Down VPS 1 Firewall with `sync-waf-ufw.sh`

Restrict inbound HTTP/HTTPS on VPS 1 to WAF edge IP ranges only so scanners like Shodan and Censys cannot connect to port `443` and inspect the TLS certificate:

```bash
# HTTP-01 mode (allows ports 80 and 443 from Cloudflare IPs)
sudo /opt/remnawave-panel/sync-waf-ufw.sh

# DNS-01 mode (allows port 443 only from Cloudflare IPs)
sudo ALLOW_PORT_80=0 /opt/remnawave-panel/sync-waf-ufw.sh
```

Keep SSH restricted to your management IP (or VPN/Tailscale), and run `sync-waf-ufw.sh` periodically via cron or systemd timer to stay current with WAF IP range updates.

### 4. Enforce `X-Origin-Secret` via WAF Transform Rule

Add a WAF **Transform Rule (Modify Request Header)** for your panel hostname that sets a static header on every proxied request:

- **Header name:** `X-Origin-Secret`
- **Value:** the secret printed by `install-panel-caddy.sh` (stored in `/opt/remnawave-panel/.env`)

Both `caddy/Caddyfile.panel.template` and `caddy/Caddyfile.panel.dns01.template` reject any request without a matching `X-Origin-Secret` header using `abort`, dropping direct-IP or WAF-bypass connections immediately without returning an HTTP response.

### 5. Protect the Panel UI with WAF Access & Passkeys

- Put the panel hostname behind **WAF Access / Zero Trust** (e.g. Cloudflare Access) so unauthenticated visitors never reach the Remnawave login page.
- Enable **Passkeys** in the Remnawave Panel for admin authentication and disable password login.
- Add a WAF Access bypass / allow rule for `/api/*` scoped strictly to **VPS 2's IP address** so the subscription page can reach the panel API while the UI remains locked behind Access.

> [!NOTE]
> Make sure the Transform Rule injecting `X-Origin-Secret` applies to `/api/*` as well so VPS 2's requests through the WAF are accepted by Caddy.

## Maintenance

Check service status, domains, certificates, and container health:

```bash
# VPS 1 (Panel)
sudo /opt/remnawave-panel/panel-status.sh

# VPS 2 (Subscription Page)
sudo /opt/remnawave-subpage/subpage-status.sh
```

Back up the panel PostgreSQL database and `.env` (saved with `0600` permissions under `/opt/remnawave-panel/backups/`):

```bash
sudo /opt/remnawave-panel/backup-panel-db.sh
```

Refresh WAF IP allowlists in UFW on VPS 1:

```bash
sudo /opt/remnawave-panel/sync-waf-ufw.sh
```

Check containers and logs:

```bash
docker ps
docker logs remnawave --tail=100
```

Container image versions are pinned in `docker/panel/docker-compose.yml` and `docker/subpage/docker-compose.yml`. Both Compose files set `GODEBUG: "multipathtcp=0"` on Caddy.

Uninstall a stack (add `PURGE_DATA=1` to also remove `.env`, certificates, Caddy data, and database volumes):

```bash
# VPS 1 (Panel)
sudo /opt/remnawave-panel/uninstall-panel.sh
sudo PURGE_DATA=1 /opt/remnawave-panel/uninstall-panel.sh

# VPS 2 (Subscription Page)
sudo /opt/remnawave-subpage/uninstall-subpage.sh
sudo PURGE_DATA=1 /opt/remnawave-subpage/uninstall-subpage.sh
```
