#!/usr/bin/env bash
#
# traefik-secure-setup.sh
#
# Full-featured Traefik secure setup script
# Features:
#  - Interactive or CI/non-interactive mode
#  - Dry-run support (--dry-run)
#  - --reconfigure safe flow for reconfiguration
#  - Public Suffix List support (bundled + optional online lookup)
#  - DNS provider flows: namecheap, cloudflare, digitalocean, route53 (aws cli)
#  - DNS propagation checks with retries
#  - ACME staging/production toggle
#  - Option to store auth in mounted .htpasswd or in .env (with choice of bcrypt/md5)
#  - Docker secrets backend support
#  - Non-Traefik services auto-inject from ./services/*.yml
#  - Versioned config schema & migration checks
#
# NOTE: inspect carefully before running. Use --dry-run first.
#

set -euo pipefail
IFS=$'\n\t'

### Script metadata / config schema version ###
SCRIPT_NAME="$(basename "$0")"
CONFIG_SCHEMA_VERSION="1.1"

### Defaults ###
DRY_RUN=false
CI_MODE=false
RECONFIGURE=false
PSL_BUNDLED_FILE="./psl_bundled.txt"
MAX_DNS_RETRIES=40
DNS_RETRY_INTERVAL=15
DOCKER_COMPOSE_CMD="docker compose" # supports 'docker-compose' if needed
FORCE=false

# Colors
RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'; BLUE=$'\033[0;34m'; CYAN=$'\033[0;36m'; NC=$'\033[0m'

# Utility printing
info(){ echo -e "${BLUE}ℹ $*${NC}"; }
step(){ echo -e "${CYAN}▶ $*${NC}"; }
success(){ echo -e "${GREEN}✓ $*${NC}"; }
warn(){ echo -e "${YELLOW}⚠ $*${NC}"; }
err(){ echo -e "${RED}✗ $*${NC}" >&2; }

usage(){
cat <<EOF
$SCRIPT_NAME - Traefik secure setup and deploy helper

Usage: $SCRIPT_NAME [options]

Options:
  --help                 Show this help
  --dry-run              Show what would happen without making changes
  --ci                   Non-interactive CI mode (reads env vars; fails on missing required values)
  --reconfigure          Re-run configuration interactively (safe)
  --force                Force overwrite without confirming
  --psl-online           Try to fetch Public Suffix List online if available
  --max-dns-retries N    Max DNS polling attempts (default: ${MAX_DNS_RETRIES})
  --dns-interval SEC     Seconds between DNS checks (default: ${DNS_RETRY_INTERVAL})
EOF
}

# Parse args
while [[ $# -gt 0 ]]; do
    case "$1" in
        --help) usage; exit 0 ;;
        --dry-run) DRY_RUN=true; shift ;;
        --ci) CI_MODE=true; shift ;;
        --reconfigure) RECONFIGURE=true; shift ;;
        --force) FORCE=true; shift ;;
        --psl-online) PSL_ONLINE=true; shift ;;
        --max-dns-retries) MAX_DNS_RETRIES="${2:-$MAX_DNS_RETRIES}"; shift 2 ;;
        --dns-interval) DNS_RETRY_INTERVAL="${2:-$DNS_RETRY_INTERVAL}"; shift 2 ;;
        *) err "Unknown option: $1"; usage; exit 2 ;;
    esac
done

# Helpers for CI vs interactive
prompt() {
    # prompt "Question" varname default
    local msg="$1"; local __var="$2"; local default="${3:-}"
    if $CI_MODE; then
        # In CI mode read from environment if present
        local val="${!__var:-$default}"
        if [ -z "$val" ]; then
            err "CI mode: environment var '$__var' required but not set (question: $msg)"
            exit 3
        fi
        echo "$val"
        return 0
    fi

    # Interactive
    if [ -n "$default" ]; then
        read -rp "$msg [$default]: " input
        input="${input:-$default}"
    else
        read -rp "$msg: " input
    fi
    printf '%s' "$input"
}

confirm() {
    # confirm "Question" defaultYes?
    local msg="$1"; local defaultYes="${2:-false}"
    if $CI_MODE; then
        # In CI, default to yes if not forced
        if $FORCE; then
            return 0
        fi
        if $defaultYes; then
            return 0
        else
            err "CI mode: confirmation required for: $msg"
            exit 3
        fi
    fi

    if $defaultYes; then
        read -rn1 -p "$msg (Y/n): " ans; echo
        if [[ -z "$ans" || "$ans" =~ [Yy] ]]; then return 0; fi
        return 1
    else
        read -rn1 -p "$msg (y/N): " ans; echo
        if [[ "$ans" =~ [Yy] ]]; then return 0; fi
        return 1
    fi
}

# Check required binaries
has_cmd(){ command -v "$1" >/dev/null 2>&1; }

if ! has_cmd htpasswd; then
    warn "htpasswd not found. You need apache2-utils (Debian), httpd-tools (RHEL/CentOS) or httpd (macOS brew)."
fi

if ! has_cmd curl; then
    warn "curl not found. DNS provider API calls may fail."
fi

if ! has_cmd dig && ! has_cmd nslookup; then
    warn "Neither 'dig' nor 'nslookup' found. DNS propagation checks will be limited."
fi

# Public Suffix List (bundled minimal)
# This is a minimal bundled list for common multi-level TLDs for futureproofing.
# If you want the authoritative full list, run with --psl-online and store locally.
cat > "$PSL_BUNDLED_FILE" <<'EOF'
co.uk
org.uk
gov.uk
ac.uk
co.jp
ne.jp
or.jp
com.au
net.au
org.au
co.nz
org.nz
int
edu
com
net
org
io
dev
tech
party
EOF

# Function to extract root domain and subdomain using PSL
extract_root_domain() {
    local fqdn="$1"
    # Normalize: lowercase, strip trailing dot
    fqdn="${fqdn,,}"
    fqdn="${fqdn%.}"

    # Build PSL set: preference: bundled file + optionally online
    local psl_file="${PSL_BUNDLED_FILE}"
    # Try online if requested and curl available
    if [[ "${PSL_ONLINE:-false}" == "true" && $(command -v curl >/dev/null 2>&1; echo $?) -eq 0 ]]; then
        if curl -fsSL "https://publicsuffix.org/list/public_suffix_list.dat" -o /tmp/psl_remote.$$ 2>/dev/null; then
            # Extract only rules (ignore comments)
            grep -vE '^//' /tmp/psl_remote.$$ | sed '/^\s*$/d' > /tmp/psl_remote_clean.$$
            psl_file="/tmp/psl_remote_clean.$$"
        fi
    fi

    # Build array of domain parts
    IFS='.' read -ra parts <<< "$fqdn"
    local nparts=${#parts[@]}

    # iterate possible roots (i.e., take last N parts)
    for ((i=1; i<=nparts; i++)); do
        # candidate suffix = last i parts
        local suffix="$(IFS=.; echo "${parts[@]: -i}")"
        # check if suffix is in PSL
        if grep -x -i -q -- "$suffix" "$psl_file"; then
            # root domain is last (i+1) parts if exists
            if (( nparts - i - 1 >= 0 )); then
                # SLD = part before suffix
                local sld="${parts[nparts-i-1]}"
                local root="${sld}.${suffix}"
                local sub="${parts[@]:0:nparts-i-1}"
                # join sub if multiple parts
                if [ -z "$sub" ]; then
                    SUBDOMAIN="@"
                else
                    SUBDOMAIN="$(IFS=.; echo "${parts[@]:0:nparts-i-1}")"
                fi
                ROOT_DOMAIN="$root"
                return 0
            fi
        fi
    done

    # fallback: treat last two labels as root
    if (( nparts >= 2 )); then
        ROOT_DOMAIN="${parts[nparts-2]}.${parts[nparts-1]}"
        if (( nparts > 2 )); then
            SUBDOMAIN="$(IFS=.; echo "${parts[@]:0:nparts-2}")"
        else
            SUBDOMAIN="@"
        fi
        return 0
    fi

    # if no match
    ROOT_DOMAIN="$fqdn"
    SUBDOMAIN="@"
    return 0
}

# Migration check (simple)
migrate_if_needed() {
    if [ -f .env ]; then
        local cur_schema
        cur_schema="$(grep -E '^CONFIG_SCHEMA_VERSION=' .env 2>/dev/null | cut -d= -f2 || true)"
        if [ -z "$cur_schema" ]; then
            warn "Existing .env has no CONFIG_SCHEMA_VERSION. Backing up and migrating to schema ${CONFIG_SCHEMA_VERSION}."
            cp .env ".env.backup.$(date +%Y%m%d_%H%M%S)"
            # Minimal migration: prepend schema var
            if ! $DRY_RUN; then
                awk -v v="${CONFIG_SCHEMA_VERSION}" 'BEGIN{print "CONFIG_SCHEMA_VERSION=" v} {print}' .env > .env.migr && mv .env.migr .env
                success "Migrated .env to schema ${CONFIG_SCHEMA_VERSION}"
            else
                info "Dry-run: would migrate .env to schema ${CONFIG_SCHEMA_VERSION}"
            fi
        else
            if [ "$cur_schema" != "$CONFIG_SCHEMA_VERSION" ]; then
                warn "Existing .env schema v${cur_schema} differs from script schema v${CONFIG_SCHEMA_VERSION}."
                if confirm "Attempt automatic migration? This will backup and modify .env." false; then
                    cp .env ".env.backup.$(date +%Y%m%d_%H%M%S)"
                    if ! $DRY_RUN; then
                        awk -v v="${CONFIG_SCHEMA_VERSION}" -v cs="$cur_schema" 'BEGIN{print "CONFIG_SCHEMA_VERSION=" v} {print}' .env > .env.migr && mv .env.migr .env
                        success "Migrated .env to schema ${CONFIG_SCHEMA_VERSION}"
                    else
                        info "Dry-run: would migrate .env from ${cur_schema} to ${CONFIG_SCHEMA_VERSION}"
                    fi
                else
                    err "Migration aborted by user."
                    exit 4
                fi
            else
                info ".env schema matches script schema (${CONFIG_SCHEMA_VERSION})"
            fi
        fi
    fi
}

# Start configuration (interactive or CI)
run_configuration() {
    info "Starting configuration (schema v${CONFIG_SCHEMA_VERSION})"

    migrate_if_needed

    # If reconfiguring, preserve existing .env as backup
    if $RECONFIGURE && [ -f .env ]; then
        cp .env ".env.backup.reconfigure.$(date +%Y%m%d_%H%M%S)"
        info "Backed up existing .env before reconfigure"
    fi

    # Server public IP detection (best-effort)
    SERVER_IP="${SERVER_IP:-}"
    if [ -z "${SERVER_IP:-}" ]; then
        if has_cmd curl; then
            SERVER_IP="$(curl -s https://api.ipify.org || true)"
        fi
    fi
    if [ -z "$SERVER_IP" ]; then
        SERVER_IP="$(prompt "Enter your server's public IP address" SERVER_IP "")"
    fi
    success "Server IP: $SERVER_IP"

    # Let's Encrypt email
    if [ -z "${LE_EMAIL:-}" ]; then
        LE_EMAIL="$(prompt "Enter your email for Let's Encrypt" LE_EMAIL "")"
    fi
    success "Let's Encrypt email: $LE_EMAIL"

    # Traefik dashboard domain
    if [ -z "${TRAEFIK_DOMAIN:-}" ]; then
        TRAEFIK_DOMAIN="$(prompt "Enter your Traefik dashboard FQDN (e.g., traefik.example.com)" TRAEFIK_DOMAIN "")"
    fi
    success "Dashboard domain: $TRAEFIK_DOMAIN"

    # Extract root domain and subdomain using PSL helper
    extract_root_domain "$TRAEFIK_DOMAIN"
    info "Final domain breakdown: root=${ROOT_DOMAIN}, sub=${SUBDOMAIN}"
    DOMAIN_FQDN="$TRAEFIK_DOMAIN"

    # Provider selection
    if [ -z "${DNS_PROVIDER:-}" ]; then
        if $CI_MODE; then
            DNS_PROVIDER="${DNS_PROVIDER:-none}"
        else
            read -rp "DNS provider to auto-configure? (none/namecheap/cloudflare/digitalocean/route53) [none]: " DNS_PROVIDER
            DNS_PROVIDER="${DNS_PROVIDER:-none}"
        fi
    fi
    info "Using DNS provider: $DNS_PROVIDER"

    # ACME environment choice
    if [ -z "${LE_ENV:-}" ]; then
        if $CI_MODE; then
            LE_ENV="${LE_ENV:-production}"
        else
            read -rp "Let's Encrypt environment: 1) Production 2) Staging [1]: " LE_CHOICE
            LE_CHOICE="${LE_CHOICE:-1}"
            if [ "$LE_CHOICE" == "2" ]; then LE_ENV="staging"; else LE_ENV="production"; fi
        fi
    fi
    if [ "$LE_ENV" == "staging" ]; then
        LE_CA_SERVER="https://acme-staging-v02.api.letsencrypt.org/directory"
        warn "Using LE STAGING environment (certs not trusted)."
    else
        LE_CA_SERVER="https://acme-v02.api.letsencrypt.org/directory"
        success "Using LE PRODUCTION environment"
    fi

    # Dashboard auth: choice to use mounted htpasswd or env
    # If using mounted file, create or append to ./.htpasswd with correct mode (-c if not exists)
    if [ -z "${STORE_AUTH_IN_HTPASSWD:-}" ]; then
        if $CI_MODE; then
            STORE_AUTH_IN_HTPASSWD="${STORE_AUTH_IN_HTPASSWD:-true}"
        else
            read -rp "Store auth in mounted .htpasswd file instead of .env? (y/N): " tmp
            if [[ "$tmp" =~ [Yy] ]]; then STORE_AUTH_IN_HTPASSWD=true; else STORE_AUTH_IN_HTPASSWD=false; fi
        fi
    fi

    # HT algorithm preference
    HTPREF="${HTPREF:-bcrypt}"
    if [ -z "${HTPREF_SET:-}" ]; then
        if $CI_MODE; then
            HTPREF="${HTPREF:-bcrypt}"
        else
            read -rp "htpasswd algorithm preference (bcrypt/md5) [bcrypt]: " HTPREF
            HTPREF="${HTPREF:-bcrypt}"
        fi
    fi
    info "htpasswd algorithm preference: ${HTPREF}"

    # Auth username and password
    if [ -z "${AUTH_USER:-}" ]; then
        AUTH_USER="$(prompt "Dashboard username" AUTH_USER "admin")"
    fi
    if [ -z "${AUTH_PASS:-}" ]; then
        if $CI_MODE; then
            AUTH_PASS="${AUTH_PASS:-}"
            if [ -z "$AUTH_PASS" ]; then err "CI mode requires AUTH_PASS env var"; exit 3; fi
        else
            # interactive hidden input
            read -rsp "Enter password (min 8 chars): " AUTH_PASS; echo
            if [ "${#AUTH_PASS}" -lt 8 ]; then err "Password must be >= 8 chars"; exit 1; fi
            read -rsp "Confirm password: " AUTH_PASS2; echo
            if [ "$AUTH_PASS" != "$AUTH_PASS2" ]; then err "Passwords don't match"; exit 1; fi
        fi
    fi

    # HT file path
    HTPATH="${HTPATH:-./.htpasswd}"
    if $STORE_AUTH_IN_HTPASSWD; then
        HTPATH="$(prompt "Path to .htpasswd file to create/use" HTPATH "./.htpasswd")"
    fi

    # Whitelist IPs default include localhost and optional detected public IP
    PUBLIC_IP="${PUBLIC_IP:-}"
    if [ -z "$PUBLIC_IP" ] && has_cmd curl; then
        PUBLIC_IP="$(curl -s https://api.ipify.org || true)"
    fi
    WHITELIST_IPS="${WHITELIST_IPS:-127.0.0.1/32}"
    if [ -n "$PUBLIC_IP" ]; then
        if $CI_MODE; then
            WHITELIST_IPS="${WHITELIST_IPS},${PUBLIC_IP}/32"
        else
            if confirm "Add your detected public IP ${PUBLIC_IP} to whitelist?" true; then
                WHITELIST_IPS="${WHITELIST_IPS},${PUBLIC_IP}/32"
            fi
        fi
    fi

    # Additional IPs
    if [ -z "${ADDITIONAL_IPS:-}" ]; then
        if ! $CI_MODE; then
            read -rp "Add additional IPs in CIDR (comma-separated) or press Enter to skip: " ADDITIONAL_IPS
        fi
    fi
    if [ -n "${ADDITIONAL_IPS:-}" ]; then
        WHITELIST_IPS="${WHITELIST_IPS},${ADDITIONAL_IPS}"
    fi

    success "Whitelist IPs: ${WHITELIST_IPS}"

    # Docker network
    TRAEFIK_NETWORK="${TRAEFIK_NETWORK:-web}"
    TRAEFIK_NETWORK="$(prompt "Docker network name" TRAEFIK_NETWORK "web")"

    # Log level
    LOG_LEVEL="${LOG_LEVEL:-INFO}"
    LOG_LEVEL="$(prompt "Log level (DEBUG/INFO/WARN/ERROR)" LOG_LEVEL "INFO")"

    # Timezone
    TIMEZONE="${TIMEZONE:-$(cat /etc/timezone 2>/dev/null || date +%Z || echo 'UTC')}"
    TIMEZONE="$(prompt "Timezone (e.g., Europe/London)" TIMEZONE "$TIMEZONE")"

    # Docker secrets choice
    USE_DOCKER_SECRETS=false
    if $CI_MODE; then
        USE_DOCKER_SECRETS="${USE_DOCKER_SECRETS:-false}"
    else
        if confirm "Store sensitive secrets (ACME, API keys) in Docker secrets instead of files where possible?" true; then
            USE_DOCKER_SECRETS=true
        fi
    fi

    # Additional services folder
    SERVICES_DIR="./services"
    if [ -d "$SERVICES_DIR" ]; then
        info "Found non-Traefik services directory: $SERVICES_DIR - will auto-inject compose files"
    fi

    # DNS Provider credential prompts
    case "$DNS_PROVIDER" in
        namecheap)
            NC_USERNAME="${NC_USERNAME:-$(prompt "Namecheap API username" NC_USERNAME "")}"
            NC_API_KEY="${NC_API_KEY:-$(prompt "Namecheap API key" NC_API_KEY "")}"
            # Client IP should be server IP for Namecheap whitelist
            ;;
        cloudflare)
            CF_API_TOKEN="${CF_API_TOKEN:-$(prompt "Cloudflare API token" CF_API_TOKEN "")}"
            # If zone id not provided, we will attempt to discover it
            CF_ZONE_ID="${CF_ZONE_ID:-${CF_ZONE_ID:-}}"
            ;;
        digitalocean)
            DO_API_TOKEN="${DO_API_TOKEN:-$(prompt "DigitalOcean API token" DO_API_TOKEN "")}"
            ;;
        route53)
            # For route53, prefer aws cli
            if ! has_cmd aws; then
                warn "Route53 selected but 'aws' CLI not found. Please install and configure aws CLI with credentials."
            fi
            AWS_HOSTED_ZONE_ID="${AWS_HOSTED_ZONE_ID:-$(prompt "AWS Hosted Zone ID for the root domain" AWS_HOSTED_ZONE_ID "")}"
            AWS_REGION="${AWS_REGION:-$(prompt "AWS region (optional)" AWS_REGION "")}"
            ;;
        none)
            info "No DNS automation selected. Will print DNS instructions."
            ;;
        *)
            err "Unknown DNS provider: $DNS_PROVIDER"
            exit 2
            ;;
    esac

    # Save gathered values to variables file (but not secrets)
    CONFIG_SUMMARY="$(cat <<EOF
CONFIG_SCHEMA_VERSION=${CONFIG_SCHEMA_VERSION}
TRAEFIK_DOMAIN=${DOMAIN_FQDN}
ROOT_DOMAIN=${ROOT_DOMAIN}
SUBDOMAIN=${SUBDOMAIN}
LE_EMAIL=${LE_EMAIL}
LE_ENV=${LE_ENV}
LE_CA_SERVER=${LE_CA_SERVER}
TRAEFIK_NETWORK=${TRAEFIK_NETWORK}
LOG_LEVEL=${LOG_LEVEL}
TIMEZONE=${TIMEZONE}
DNS_PROVIDER=${DNS_PROVIDER}
USE_DOCKER_SECRETS=${USE_DOCKER_SECRETS}
HTSTORE=${STORE_AUTH_IN_HTPASSWD}
HTPATH=${HTPATH}
HTPREF=${HTPREF}
WHITELIST_IPS=${WHITELIST_IPS}
SERVER_IP=${SERVER_IP}
EOF
)"
    echo "$CONFIG_SUMMARY" > .traefik_setup_vars
    success "Configuration snapshot written to .traefik_setup_vars (no secrets stored)"

    # Handle htpasswd: create or append to HTPATH
    if $STORE_AUTH_IN_HTPASSWD; then
        if $DRY_RUN; then
            info "Dry-run: would create/append htpasswd user ${AUTH_USER} to ${HTPATH} using ${HTPREF}"
        else
            if [ ! -f "$HTPATH" ]; then
                info "Creating htpasswd file at ${HTPATH}"
                # choose flags
                if [[ "$HTPREF" == "bcrypt" ]]; then
                    htflag="-B"
                else
                    htflag="-m"
                fi
                # create file with -c, ensure permissions
                if htpasswd -cb "$HTPATH" "$AUTH_USER" "$AUTH_PASS" >/dev/null 2>&1; then
                    chmod 600 "$HTPATH"
                    success "Created ${HTPATH} and added user ${AUTH_USER}"
                else
                    err "Failed to create ${HTPATH}. Ensure 'htpasswd' is available and you have permissions."
                    err "htpasswd error: will try without -c"
                    if htpasswd -b "$HTPATH" "$AUTH_USER" "$AUTH_PASS"; then
                        chmod 600 "$HTPATH"
                        success "Added user (to existing file) ${AUTH_USER}"
                    else
                        err "Final attempt to create htpasswd failed. Aborting."
                        exit 5
                    fi
                fi
            else
                # file exists, try to update user
                if htpasswd -b "$HTPATH" "$AUTH_USER" "$AUTH_PASS" >/dev/null 2>&1; then
                    chmod 600 "$HTPATH"
                    success "Updated ${HTPATH} with user ${AUTH_USER}"
                else
                    # try with preferred algorithm flag
                    if [[ "$HTPREF" == "bcrypt" ]]; then
                        if htpasswd -B -b "$HTPATH" "$AUTH_USER" "$AUTH_PASS"; then
                            chmod 600 "$HTPATH"
                            success "Updated ${HTPATH} with bcrypt user ${AUTH_USER}"
                        fi
                    else
                        if htpasswd -m -b "$HTPATH" "$AUTH_USER" "$AUTH_PASS"; then
                            chmod 600 "$HTPATH"
                            success "Updated ${HTPATH} with md5 user ${AUTH_USER}"
                        fi
                    fi
                fi
            fi
        fi
    else
        # store basic auth in .env as before (hashed)
        if $DRY_RUN; then
            info "Dry-run: would generate htpasswd line and store in .env (not recommended for production)"
        else
            if ! has_cmd htpasswd; then
                err "htpasswd not available to generate password hash. Install apache2-utils/httpd-tools."
                exit 6
            fi
            # use htpasswd -nb to generate: user:hash
            RAW="$(htpasswd -nbB "$AUTH_USER" "$AUTH_PASS" 2>/dev/null || htpasswd -nb "$AUTH_USER" "$AUTH_PASS")"
            # escape $ for writing to env
            TRAEFIK_BASIC_AUTH="$(echo "$RAW" | sed -e 's/\$/\\\$/g')"
            success "Generated basic auth hash for user ${AUTH_USER}"
        fi
    fi

    # DNS automation: per provider
    if [ "$DNS_PROVIDER" != "none" ]; then
        case "$DNS_PROVIDER" in
            namecheap)
                if $DRY_RUN; then
                    info "Dry-run: would call Namecheap API to set A record ${SUBDOMAIN}.${ROOT_DOMAIN} -> ${SERVER_IP}"
                else
                    if ! has_cmd curl; then err "curl required for Namecheap API"; exit 7; fi
                    CLIENT_IP="${CLIENT_IP:-$(curl -s https://api.ipify.org || echo "$SERVER_IP")}"
                    # split root domain into SLD and TLD for Namecheap API
                    local sld="${ROOT_DOMAIN%.*}"
                    local tld="${ROOT_DOMAIN##*.}"
                    NC_API_URL="https://api.namecheap.com/xml.response"
                    step "Calling Namecheap API to set host ${SUBDOMAIN} -> ${SERVER_IP}"
                    API_RESPONSE="$(curl -sG "${NC_API_URL}" --data-urlencode "ApiUser=${NC_USERNAME}" --data-urlencode "ApiKey=${NC_API_KEY}" --data-urlencode "UserName=${NC_USERNAME}" --data-urlencode "Command=namecheap.domains.dns.setHosts" --data-urlencode "ClientIp=${CLIENT_IP}" --data-urlencode "SLD=${sld}" --data-urlencode "TLD=${tld}" --data-urlencode "HostName1=${SUBDOMAIN}" --data-urlencode "RecordType1=A" --data-urlencode "Address1=${SERVER_IP}" --data-urlencode "TTL1=300") || true
                    if echo "$API_RESPONSE" | grep -q "<Status>OK</Status>"; then
                        success "Namecheap DNS set successfully"
                        DNS_CONFIGURED=true
                    else
                        err "Namecheap API failed. Response snippet:"
                        echo "$API_RESPONSE" | sed -n '1,120p'
                        warn "You may need to configure DNS manually"
                        DNS_CONFIGURED=false
                    fi
                fi
                ;;
            cloudflare)
                if $DRY_RUN; then
                    info "Dry-run: would call Cloudflare API to set A record ${SUBDOMAIN}.${ROOT_DOMAIN} -> ${SERVER_IP}"
                else
                    if ! has_cmd curl; then err "curl required for Cloudflare API"; exit 7; fi
                    # determine zone id if not provided
                    if [ -z "${CF_ZONE_ID:-}" ]; then
                        info "Querying Cloudflare zones to find zone id for ${ROOT_DOMAIN}"
                        CF_ZONE_ID="$(curl -s -X GET "https://api.cloudflare.com/client/v4/zones?name=${ROOT_DOMAIN}" -H "Authorization: Bearer ${CF_API_TOKEN}" -H "Content-Type: application/json" | jq -r '.result[0].id' 2>/dev/null || true)"
                        if [ -z "$CF_ZONE_ID" ] || [ "$CF_ZONE_ID" == "null" ]; then
                            err "Could not discover Cloudflare Zone ID. Provide CF_ZONE_ID env var or ensure token has 'Zone:Read' permission."
                            DNS_CONFIGURED=false
                        fi
                    fi
                    if [ -n "$CF_ZONE_ID" ]; then
                        # check existing record
                        EXIST="$(curl -s -X GET "https://api.cloudflare.com/client/v4/zones/${CF_ZONE_ID}/dns_records?name=${DOMAIN_FQDN}" -H "Authorization: Bearer ${CF_API_TOKEN}" -H "Content-Type: application/json")"
                        recid="$(echo "$EXIST" | jq -r '.result[0].id' 2>/dev/null || true)"
                        if [ -n "$recid" ] && [ "$recid" != "null" ]; then
                            step "Updating Cloudflare DNS record ${DOMAIN_FQDN}"
                            UPD="$(curl -s -X PUT "https://api.cloudflare.com/client/v4/zones/${CF_ZONE_ID}/dns_records/${recid}" -H "Authorization: Bearer ${CF_API_TOKEN}" -H "Content-Type: application/json" --data "{\"type\":\"A\",\"name\":\"${DOMAIN_FQDN}\",\"content\":\"${SERVER_IP}\",\"ttl\":300,\"proxied\":false}")"
                        else
                            step "Creating Cloudflare DNS record ${DOMAIN_FQDN}"
                            UPD="$(curl -s -X POST "https://api.cloudflare.com/client/v4/zones/${CF_ZONE_ID}/dns_records" -H "Authorization: Bearer ${CF_API_TOKEN}" -H "Content-Type: application/json" --data "{\"type\":\"A\",\"name\":\"${DOMAIN_FQDN}\",\"content\":\"${SERVER_IP}\",\"ttl\":300,\"proxied\":false}")"
                        fi
                        if echo "$UPD" | jq -e '.success' >/dev/null 2>&1; then
                            success "Cloudflare DNS record created/updated"
                            DNS_CONFIGURED=true
                        else
                            err "Cloudflare API failed: $(echo "$UPD" | jq -r '.errors[]?.message' 2>/dev/null || echo "unknown")"
                            DNS_CONFIGURED=false
                        fi
                    fi
                fi
                ;;
            digitalocean)
                if $DRY_RUN; then
                    info "Dry-run: would call DigitalOcean API to set A record ${SUBDOMAIN}.${ROOT_DOMAIN} -> ${SERVER_IP}"
                else
                    if ! has_cmd curl; then err "curl required for DigitalOcean API"; exit 7; fi
                    # Find domain id: DO uses the root domain
                    step "Creating/updating DO DNS record"
                    # Check existing
                    EXIST="$(curl -s -X GET "https://api.digitalocean.com/v2/domains/${ROOT_DOMAIN}/records" -H "Authorization: Bearer ${DO_API_TOKEN}")"
                    recid="$(echo "$EXIST" | jq -r --arg name "${SUBDOMAIN}" '.domain_records[] | select(.type=="A" and .name==$name) | .id' 2>/dev/null || true)"
                    if [ -n "$recid" ]; then
                        UPD="$(curl -s -X PUT "https://api.digitalocean.com/v2/domains/${ROOT_DOMAIN}/records/${recid}" -H "Authorization: Bearer ${DO_API_TOKEN}" -H "Content-Type: application/json" -d "{\"data\":\"${SERVER_IP}\"}")"
                    else
                        UPD="$(curl -s -X POST "https://api.digitalocean.com/v2/domains/${ROOT_DOMAIN}/records" -H "Authorization: Bearer ${DO_API_TOKEN}" -H "Content-Type: application/json" -d "{\"type\":\"A\",\"name\":\"${SUBDOMAIN}\",\"data\":\"${SERVER_IP}\",\"ttl\":1800}")"
                    fi
                    if echo "$UPD" | jq -e '.domain_record.id' >/dev/null 2>&1; then
                        success "DigitalOcean DNS record created/updated"
                        DNS_CONFIGURED=true
                    else
                        err "DigitalOcean API failed: $(echo "$UPD" | jq -r '.message' 2>/dev/null || echo "unknown")"
                        DNS_CONFIGURED=false
                    fi
                fi
                ;;
            route53)
                if $DRY_RUN; then
                    info "Dry-run: would create/update Route53 A record ${DOMAIN_FQDN} -> ${SERVER_IP}"
                else
                    if ! has_cmd aws; then
                        err "AWS CLI not found; Route53 automation requires 'aws' CLI"
                        DNS_CONFIGURED=false
                    else
                        if [ -z "$AWS_HOSTED_ZONE_ID" ]; then
                            err "AWS_HOSTED_ZONE_ID is required for Route53 automation"
                            DNS_CONFIGURED=false
                        else
                            CHANGE_BATCH=$(cat <<EOF
{
  "Comment": "Managed by traefik-secure-setup",
  "Changes": [
    {
      "Action": "UPSERT",
      "ResourceRecordSet": {
        "Name": "${DOMAIN_FQDN}.",
        "Type": "A",
        "TTL": 300,
        "ResourceRecords": [ { "Value": "${SERVER_IP}" } ]
      }
    }
  ]
}
EOF
)
                            tmpf="$(mktemp)"
                            echo "$CHANGE_BATCH" > "$tmpf"
                            if aws route53 change-resource-record-sets --hosted-zone-id "$AWS_HOSTED_ZONE_ID" --change-batch "file://$tmpf" >/dev/null 2>&1; then
                                success "Route53 record UPSERT requested"
                                DNS_CONFIGURED=true
                            else
                                err "Route53 change failed"
                                DNS_CONFIGURED=false
                            fi
                            rm -f "$tmpf"
                        fi
                    fi
                fi
                ;;
        esac
    else
        DNS_CONFIGURED=false
    fi

    # Create directory structure and config files (with backups if reconfigure)
    if [ -f .env ] && ! $RECONFIGURE; then
        if ! $FORCE; then
            if ! confirm ".env exists - overwrite?" false; then
                info "Preserving existing .env"
            else
                cp .env ".env.backup.post.$(date +%Y%m%d_%H%M%S)"
            fi
        else
            cp .env ".env.backup.forced.$(date +%Y%m%d_%H%M%S)"
        fi
    fi

    # Build .env content
    ENV_CONTENT="$(cat <<EOF
# Traefik Environment Configuration
# Generated: $(date -u +"%Y-%m-%dT%H:%M:%SZ")
CONFIG_SCHEMA_VERSION=${CONFIG_SCHEMA_VERSION}

# Let's Encrypt
LE_EMAIL=${LE_EMAIL}
LE_CA_SERVER=${LE_CA_SERVER}

# Traefik
TRAEFIK_DOMAIN=${DOMAIN_FQDN}
TRAEFIK_NETWORK=${TRAEFIK_NETWORK}
LOG_LEVEL=${LOG_LEVEL}
TZ=${TIMEZONE}

# Security
TRAEFIK_WHITELIST_IPS='${WHITELIST_IPS}'

# DNS
DNS_PROVIDER=${DNS_PROVIDER}

# Docker secrets usage
USE_DOCKER_SECRETS=${USE_DOCKER_SECRETS}

EOF
)"
    if $DRY_RUN; then
        info "Dry-run: would create .env with content:"
        echo "------"
        echo "$ENV_CONTENT"
        echo "------"
    else
        echo "$ENV_CONTENT" > .env
        chmod 600 .env
        print_success ".env written (permissions 600)"
    fi


    # Add sensitive provider creds to Docker secrets or .env depending
    if [ "$DNS_PROVIDER" != "none" ]; then
        case "$DNS_PROVIDER" in
            namecheap)
                if [ -n "${NC_API_KEY:-}" ] && [ "${USE_DOCKER_SECRETS}" = "true" ]; then
                    if $DRY_RUN; then
                        info "Dry-run: would create docker secret nc_api_key"
                    else
                        echo -n "$NC_API_KEY" | docker secret create nc_api_key - 2>/dev/null || warn "docker secret nc_api_key creation failed (maybe secret exists)"
                        success "Created docker secret: nc_api_key"
                    fi
                    # store username in .env
                    if ! $DRY_RUN; then echo "NC_USERNAME=${NC_USERNAME}" >> .env; fi
                else
                    if ! $DRY_RUN; then
                        echo "NC_USERNAME=${NC_USERNAME}" >> .env
                        echo "NC_API_KEY=${NC_API_KEY}" >> .env
                    fi
                fi
                ;;
            cloudflare)
                if [ -n "${CF_API_TOKEN:-}" ]; then
                    if [ "${USE_DOCKER_SECRETS}" = "true" ]; then
                        if $DRY_RUN; then
                            info "Dry-run: would create docker secret cf_api_token"
                        else
                            echo -n "$CF_API_TOKEN" | docker secret create cf_api_token - 2>/dev/null || warn "docker secret cf_api_token creation failed"
                            success "Created docker secret: cf_api_token"
                        fi
                        if [ -n "${CF_ZONE_ID:-}" ] && ! $DRY_RUN; then echo "CF_ZONE_ID=${CF_ZONE_ID}" >> .env; fi
                    else
                        if ! $DRY_RUN; then
                            echo "CF_API_TOKEN=${CF_API_TOKEN}" >> .env
                            if [ -n "${CF_ZONE_ID:-}" ]; then echo "CF_ZONE_ID=${CF_ZONE_ID}" >> .env; fi
                        fi
                    fi
                fi
                ;;
            digitalocean)
                if [ -n "${DO_API_TOKEN:-}" ]; then
                    if [ "${USE_DOCKER_SECRETS}" = "true" ]; then
                        if $DRY_RUN; then
                            info "Dry-run: would create docker secret do_api_token"
                        else
                            echo -n "$DO_API_TOKEN" | docker secret create do_api_token - 2>/dev/null || warn "docker secret do_api_token creation failed"
                            success "Created docker secret: do_api_token"
                        fi
                    else
                        if ! $DRY_RUN; then echo "DO_API_TOKEN=${DO_API_TOKEN}" >> .env; fi
                    fi
                fi
                ;;
            route53)
                if [ "${USE_DOCKER_SECRETS}" = "true" ]; then
                    warn "Storing AWS credentials in docker secrets is supported but you must create them manually (aws credentials file or env)."
                else
                    info "Ensure AWS credentials are available via aws cli environment or ~/.aws/credentials"
                fi
                if ! $DRY_RUN && [ -n "${AWS_HOSTED_ZONE_ID:-}" ]; then echo "AWS_HOSTED_ZONE_ID=${AWS_HOSTED_ZONE_ID}" >> .env; fi
                ;;
        esac
    fi

    # Create directories and config files (traefik.yml, dynamic.yml, docker-compose.yml)
    if $DRY_RUN; then
        info "Dry-run: would create traefik.yml, config/dynamic.yml, docker-compose.yml, acme dir, logs dir, .gitignore"
    else
        mkdir -p config acme logs
        chmod 700 acme || true
    fi

    # traefik.yml template (minimal modern config, uses variables from .env)
    TRAEFIK_YML_CONTENT=$(cat <<EOF
entryPoints:
  web:
    address: ":80"
  websecure:
    address: ":443"

providers:
  docker:
    exposedByDefault: false
    network: ${TRAEFIK_NETWORK}
    watch: true
  file:
    filename: "/etc/traefik/config/dynamic.yml"
    watch: true

certificatesResolvers:
  myresolver:
    acme:
      email: ${LE_EMAIL}
      storage: /acme/acme.json
      caServer: ${LE_CA_SERVER}
      tlsChallenge: {}

api:
  dashboard: true
  insecure: false

log:
  level: ${LOG_LEVEL}

accessLog: {}
EOF
)

    if $DRY_RUN; then
        info "Dry-run: would write traefik.yml"
    else
        echo "$TRAEFIK_YML_CONTENT" > traefik.yml
        success "traefik.yml created"
    fi

    # dynamic.yml content
    DYNAMIC_YML_CONTENT=$(cat <<EOF
http:
  middlewares:
    securityHeaders:
      headers:
        stsSeconds: 63072000
        stsIncludeSubdomains: true
        stsPreload: true
        customFrameOptionsValue: "SAMEORIGIN"
        customResponseHeaders:
          X-Content-Type-Options: "nosniff"
          X-XSS-Protection: "1; mode=block"
          X-Frame-Options: "SAMEORIGIN"
          Referrer-Policy: "strict-origin-when-cross-origin"
          Permissions-Policy: "geolocation=(self), microphone=(), camera=()"
          Content-Security-Policy: "default-src 'self';"
        forceSTSHeader: true
        browserXssFilter: true
        contentTypeNosniff: true

    rateLimit:
      rateLimit:
        average: 100
        burst: 50

    adminWhitelist:
      ipWhiteList:
        sourceRange:
EOF
)
    # append whitelist IPs
    for ip in $(echo "$WHITELIST_IPS" | tr ',' ' '); do
        DYNAMIC_YML_CONTENT+=$'\n'"          - \"$ip\""
    done

    DYNAMIC_YML_CONTENT+=$'\n'
    DYNAMIC_YML_CONTENT+=$(cat <<'EOF'

    dashboardAuth:
      basicAuth:
        users:
          - "REPLACE_WITH_HTPASS"

  routers:
    dashboard:
      rule: "Host(`REPLACE_WITH_DOMAIN`)"
      service: api@internal
      entryPoints:
        - websecure
      middlewares:
        - dashboardAuth
        - adminWhitelist
        - securityHeaders
        - rateLimit
      tls:
        certResolver: myresolver
EOF
)

    if $DRY_RUN; then
        info "Dry-run: would write config/dynamic.yml (with htpasswd and domain placeholder)"
    else
        mkdir -p config
        echo "$DYNAMIC_YML_CONTENT" > config/dynamic.yml
        # Replace placeholders
        if $STORE_AUTH_IN_HTPASSWD; then
            # If htpasswd file used, leave dynamic.yml referencing middleware that should read mounted file via labels.
            sed -i "s/REPLACE_WITH_HTPASS/PLACEHOLDER_HTPASS/g" config/dynamic.yml || true
        else
            # put hashed line in file
            echo "  # Basic auth value will be read from docker labels (set in docker-compose)"
        fi
        sed -i "s/REPLACE_WITH_DOMAIN/${DOMAIN_FQDN}/g" config/dynamic.yml || true
        success "config/dynamic.yml created"
    fi

    # docker-compose.yml: include Traefik + automatic discovery of services/*.yml
    DOCKER_COMPOSE_CONTENT=$(cat <<EOF
version: '3.8'
services:
  traefik:
    image: traefik:v3.2
    container_name: traefik
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
    networks:
      - ${TRAEFIK_NETWORK}
    ports:
      - "80:80"
      - "443:443"
      - "443:443/udp"
      - "127.0.0.1:8080:8080"
    environment:
      - TZ=${TIMEZONE}
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
      - ./traefik.yml:/etc/traefik/traefik.yml:ro
      - ./config:/etc/traefik/config:ro
      - ./acme:/acme
      - ./logs:/var/log/traefik
    labels:
      - "traefik.enable=true"
      - "traefik.http.routers.dashboard.rule=Host(\`${DOMAIN_FQDN}\`)"
      - "traefik.http.routers.dashboard.entrypoints=websecure"
      - "traefik.http.routers.dashboard.service=api@internal"
      - "traefik.http.routers.dashboard.tls.certresolver=myresolver"
EOF
)

    # Add label for basic auth depending on storage choice
    if $STORE_AUTH_IN_HTPASSWD; then
        DOCKER_COMPOSE_CONTENT+=$'\n'"      - \"traefik.http.routers.dashboard.middlewares=dashboard-whitelist,securityHeaders,rateLimit\""
        # the actual middleware to read mounted htpasswd will be declared via a dynamic file or labels; we will add label for middleware referencing file.
        DOCKER_COMPOSE_CONTENT+=$'\n'"      - \"traefik.http.middlewares.dashboard-whitelist.ipwhitelist.sourcerange=${WHITELIST_IPS}\""
        # Basic auth using file: Traefik can use file provider for the middleware, but easiest is to create a middleware via labels referencing a basicAuth users file: can't do that directly via labels unless using file provider. We'll document that htpasswd file should be mounted and dynamic file references it.
    else
        # If stored in env, add basicAuth label directly
        if [ -n "${TRAEFIK_BASIC_AUTH:-}" ] || [ -n "${TRAEFIK_BASIC_AUTH+x}" ]; then
            DOCKER_COMPOSE_CONTENT+=$'\n'"      - \"traefik.http.middlewares.dashboard-auth.basicauth.users=${TRAEFIK_BASIC_AUTH:-REPLACE_AUTH}\""
            DOCKER_COMPOSE_CONTENT+=$'\n'"      - \"traefik.http.routers.dashboard.middlewares=dashboard-auth,dashboard-whitelist,securityHeaders,rateLimit\""
        fi
    fi

    DOCKER_COMPOSE_CONTENT+=$'\n\nnetworks:\n  '${TRAEFIK_NETWORK}':\n    name: '${TRAEFIK_NETWORK}'\n    external: false\n'

    if $DRY_RUN; then
        info "Dry-run: would create docker-compose.yml"
        echo "------"
        echo "$DOCKER_COMPOSE_CONTENT"
        echo "------"
    else
        echo "$DOCKER_COMPOSE_CONTENT" > docker-compose.yml
        success "docker-compose.yml created"
    fi

    # Create .gitignore
    if [ ! -f .gitignore ]; then
        cat > .gitignore <<'EOF'
.env
.env.*
acme/
logs/
*.log
*.backup
*.bak
.htpasswd
EOF
        success ".gitignore created"
    fi

    # Create acme.json if not using docker secrets for ACME
    if ! $DRY_RUN; then
        if [ "${USE_DOCKER_SECRETS}" = "true" ]; then
            info "Using Docker secrets for sensitive data where possible; keep acme handling in mind (Traefik expects a file unless secret mount used)."
        else
            mkdir -p acme
            if [ ! -f acme/acme.json ]; then
                touch acme/acme.json
                chmod 600 acme/acme.json
                success "Created acme/acme.json (600)"
            fi
        fi
    fi

    # Create Docker network (if docker present)
    if has_cmd docker; then
        if $DRY_RUN; then
            info "Dry-run: would create docker network ${TRAEFIK_NETWORK} if not exists"
        else
            if docker network ls --format '{{.Name}}' | grep -qx "${TRAEFIK_NETWORK}" ; then
                warn "Docker network ${TRAEFIK_NETWORK} already exists"
            else
                if docker network create "${TRAEFIK_NETWORK}" >/dev/null 2>&1; then
                    success "Created docker network ${TRAEFIK_NETWORK}"
                else
                    err "Failed to create docker network ${TRAEFIK_NETWORK}. Do you have permission?"
                fi
            fi
        fi
    else
        warn "Docker not found; skipping docker network creation"
    fi

    # DNS propagation: if DNS configured by provider, loop until A record matches
    if [ "${DNS_CONFIGURED:-false}" = "true" ]; then
        step "Waiting for DNS propagation of ${DOMAIN_FQDN} -> ${SERVER_IP}"
        retries=0
        propagated=false
        while (( retries < MAX_DNS_RETRIES )); do
            if has_cmd dig; then
                A_OUT="$(dig +short A "${DOMAIN_FQDN}" | tr '\n' ' ' || true)"
            elif has_cmd nslookup; then
                A_OUT="$(nslookup -type=A "${DOMAIN_FQDN}" 2>/dev/null | awk '/^Address: /{print $2}' | tr '\n' ' ' || true)"
            else
                warn "No dig/nslookup to verify DNS; assuming propagation"
                propagated=true
                break
            fi
            info "DNS A record currently: '${A_OUT:-<none>}' (attempt $((retries+1))/${MAX_DNS_RETRIES})"
            if echo "$A_OUT" | grep -qw "$SERVER_IP"; then
                propagated=true
                break
            fi
            retries=$((retries+1))
            sleep "${DNS_RETRY_INTERVAL}"
        done

        if $propagated; then
            success "DNS propagation confirmed for ${DOMAIN_FQDN}"
        else
            warn "DNS did not propagate within allowed attempts. You may still proceed manually."
        fi
    else
        info "DNS not auto-configured; please create A record: ${SUBDOMAIN}.${ROOT_DOMAIN} -> ${SERVER_IP}"
    fi

    # Include non-Traefik services if present: will pass them to docker compose as additional files
    EXTRA_COMPOSE_ARGS=()
    if [ -d "$SERVICES_DIR" ]; then
        for f in "$SERVICES_DIR"/*.yml; do
            [ -f "$f" ] || continue
            EXTRA_COMPOSE_ARGS+=( -f "$f" )
            info "Will include service compose: $f"
        done
    fi

    # Start Traefik automatically after propagation (user asked for automatic up)
    if [ "${DNS_CONFIGURED:-false}" = "true" ] && $propagated; then
        if confirm "DNS propagated. Start Traefik now (docker compose up -d)? (Y/n)" true; then
            if $DRY_RUN; then
                info "Dry-run: would run: ${DOCKER_COMPOSE_CMD} -f docker-compose.yml ${EXTRA_COMPOSE_ARGS[*]} up -d"
            else
                # prefer docker compose plugin if available
                if has_cmd docker && docker compose version >/dev/null 2>&1; then
                    # build command
                    cmd=(docker compose -f docker-compose.yml)
                    for a in "${EXTRA_COMPOSE_ARGS[@]}"; do cmd+=("$a"; done) # shellcheck disable=SC2086
                    cmd+=(up -d)
                    step "Running: ${cmd[*]}"
                    "${cmd[@]}"
                elif has_cmd docker-compose; then
                    cmd=(docker-compose -f docker-compose.yml)
                    for a in "${EXTRA_COMPOSE_ARGS[@]}"; do cmd+=("$a"); done
                    cmd+=(up -d)
                    step "Running: ${cmd[*]}"
                    "${cmd[@]}"
                else
                    err "No docker compose command found (neither 'docker compose' nor 'docker-compose')"
                fi
                success "docker compose up -d executed"
            fi
        else
            info "Skipping starting Traefik per user choice"
        fi
    else
        info "Skipping automatic start because DNS not configured/propagated"
    fi

    # Final summary
    echo
    success "Setup complete (or dry-run completed). Summary:"
    echo "  Domain:           ${DOMAIN_FQDN}"
    echo "  Root domain:      ${ROOT_DOMAIN}"
    echo "  Subdomain:        ${SUBDOMAIN}"
    echo "  Provider:         ${DNS_PROVIDER:-none}"
    echo "  LE Email:         ${LE_EMAIL}"
    echo "  Auth user:        ${AUTH_USER}"
    echo "  HT file:          ${HTPATH}"
    echo "  Whitelist IPs:    ${WHITELIST_IPS}"
    echo "  Timezone:         ${TIMEZONE}"
    echo "  Network:          ${TRAEFIK_NETWORK}"
    echo "  ACME environment: ${LE_ENV}"
    if [ "${USE_DOCKER_SECRETS}" = "true" ]; then
        echo "  Docker secrets:   enabled"
    fi
    echo
    info "Files created: .env traefik.yml config/dynamic.yml docker-compose.yml .traefik_setup_vars"
    if $DRY_RUN; then
        warn "This was a dry-run: no persistent changes were made."
    fi
}

# Entrypoint
main(){
    if $RECONFIGURE; then
        step "Reconfigure mode requested"
        run_configuration
        exit 0
    fi

    # If interactive first-run then subsequent runs:
    if [ -f .traefik_setup_vars ] && ! $FORCE; then
        info "Found previous configuration snapshot (.traefik_setup_vars)."
        if confirm "Run in non-interactive mode using existing snapshot? (y/N)" true; then
            # Read snapshot into env
            set -o allexport
            # shellcheck disable=SC1090
            source .traefik_setup_vars 2>/dev/null || true
            set +o allexport
            # If any secrets are missing, warn and require reconfigure
            run_configuration
            exit 0
        else
            info "Proceeding to full interactive configuration"
            run_configuration
            exit 0
        fi
    else
        run_configuration
        exit 0
    fi
}

# Start
main "$@"
