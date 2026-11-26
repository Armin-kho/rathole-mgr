#!/usr/bin/env bash
# ==============================================================================
# Rathole Multi-Tunnel Manager Installer
# Usage:
#   bash <(curl -fsSL https://raw.githubusercontent.com/Armin-kho/rathole-mgr/main/install.sh)
#   bash <(curl -fsSL https://gh-proxy.com/https://raw.githubusercontent.com/Armin-kho/rathole-mgr/main/install.sh)
# ==============================================================================
set -euo pipefail

REPO="Armin-kho/rathole-mgr"
BRANCH="main"
MGR_URL="https://raw.githubusercontent.com/${REPO}/${BRANCH}/rathole-mgr.sh"
INSTALL_PATH="/usr/local/bin/rathole"
CORE_PATH="/usr/local/bin/rathole-core"

RED='\033[0;31m'; BWHITE='\033[1;37m'; GRAY='\033[0;90m'; NC='\033[0m'
info() { echo -e "${BWHITE}[*]${NC} $*"; }
warn() { echo -e "${GRAY}[!]${NC} $*"; }
err()  { echo -e "${RED}[x]${NC} $*" >&2; }

if [[ $EUID -ne 0 ]]; then
    err "Please run as root (sudo)."
    exit 1
fi

# Migrate legacy ELF binary from /usr/local/bin/rathole -> /usr/local/bin/rathole-core
if [[ -f "$INSTALL_PATH" ]] && ! grep -q "Rathole Multi-Tunnel Manager" "$INSTALL_PATH" 2>/dev/null; then
    if [[ ! -x "$CORE_PATH" ]]; then
        cp -f "$INSTALL_PATH" "$CORE_PATH"
        chmod +x "$CORE_PATH"
        info "Migrated engine binary -> ${CORE_PATH}"
    fi
fi

if ! command -v curl >/dev/null 2>&1; then
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update -qq && apt-get install -y -qq curl ca-certificates >/dev/null
    else
        err "'curl' is required."
        exit 1
    fi
fi

candidates=(
    "$MGR_URL"
    "https://gh-proxy.com/${MGR_URL}"
    "https://ghfast.top/${MGR_URL}"
    "https://mirror.ghproxy.com/${MGR_URL}"
    "https://ghproxy.net/${MGR_URL}"
    "https://wget.la/${MGR_URL}"
)

tmp=$(mktemp)
ok_dl=0
for url in "${candidates[@]}"; do
    info "Downloading rathole-mgr.sh (${GRAY}${url}${NC})"
    if curl -fsSL --connect-timeout 7 --max-time 45 -o "$tmp" "$url" 2>/dev/null; then
        if grep -q "Rathole Multi-Tunnel Manager" "$tmp" 2>/dev/null; then
            ok_dl=1
            break
        fi
        warn "Mirror returned unexpected content, trying next..."
    else
        warn "Download failed or timed out, trying next mirror..."
    fi
done

if [[ $ok_dl -eq 0 ]]; then
    rm -f "$tmp"
    err "Could not download rathole-mgr.sh from GitHub or any mirror."
    exit 1
fi

install -m 0755 "$tmp" "$INSTALL_PATH"
rm -f "$tmp"
info "Installed -> ${INSTALL_PATH}"

if [[ $# -gt 0 ]]; then
    exec "$INSTALL_PATH" "$@"
elif [[ -t 0 ]]; then
    exec "$INSTALL_PATH"
elif ( : < /dev/tty ) 2>/dev/null; then
    exec "$INSTALL_PATH" < /dev/tty
else
    echo -e "Run anytime with: ${RED}sudo rathole${NC}"
fi
