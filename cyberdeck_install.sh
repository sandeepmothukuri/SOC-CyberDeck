#!/usr/bin/env bash
# Prepare the project on a dedicated Linux lab host with Docker already installed.
set -eo pipefail
umask 077
trap 'echo "Installation failed near line $LINENO. Review the command above." >&2' ERR
for cmd in docker git curl openssl ip sudo; do
    command -v "$cmd" >/dev/null || { echo "Missing prerequisite: $cmd" >&2; exit 1; }
done
sudo docker info >/dev/null
sudo docker compose version
# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
MAGENTA='\033[0;35m'
NC='\033[0m' # No Color

# Configuration
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
START_TIME=$(date +%s)

# ============================================================================
# CRITICAL: Detect Installation User (for generic deployment)
# ============================================================================
INSTALL_USER="$(whoami)"
if [ -n "$SUDO_USER" ] && [ "$SUDO_USER" != "root" ]; then
    INSTALL_USER="$SUDO_USER"  # Get real user when run with sudo
fi

# Export for docker-compose, scripts, and subprocesses
export CYBERDECK_INSTALL_DIR="$SCRIPT_DIR"
export CYBERDECK_INSTALL_USER="$INSTALL_USER"


cd "$SCRIPT_DIR"
if [[ ! -f .env ]]; then
    cp .env.example .env
    echo "Review .env and replace example passwords before restarting this installer." >&2
    exit 1
fi
# CRITICAL: Write to .env file IMMEDIATELY so docker-compose has these!
# Remove old values if they exist
if [ -f "$SCRIPT_DIR/.env" ]; then
    sed -i '/^CYBERDECK_INSTALL_DIR=/d' "$SCRIPT_DIR/.env" 2>/dev/null || true
    sed -i '/^CYBERDECK_INSTALL_USER=/d' "$SCRIPT_DIR/.env" 2>/dev/null || true
fi

# Write to .env (docker-compose reads this automatically)
cat >> "$SCRIPT_DIR/.env" << ENV_VARS
CYBERDECK_INSTALL_DIR=$SCRIPT_DIR
CYBERDECK_INSTALL_USER=$INSTALL_USER
ENV_VARS

echo "✓ Installation directory: $SCRIPT_DIR"
echo "✓ Installation user: $INSTALL_USER"
echo "✓ Written to .env for docker-compose"
# ============================================================================
show_progress() {
    local message="$1"
    echo -e "${YELLOW}   ⏳ $message${NC}"
}


if [[ ! -e attack-navigator ]]; then
    git clone https://github.com/mitre-attack/attack-navigator.git
fi
[[ -f attack-navigator/Dockerfile ]] || { echo "Missing Navigator Dockerfile. Existing files were preserved." >&2; exit 1; }
# Get host IP
HOST_IP=$(hostname -I | awk '{print $1}')
MISP_URL="https://${HOST_IP}:7003"
echo -e "${CYAN}   [CONFIG]${NC} Host IP detected: $HOST_IP"
echo -e "${CYAN}   [CONFIG]${NC} MISP URL: $MISP_URL"

# Update .env
if grep -q "^MISP_BASE_URL=" .env; then
    sed -i "s|^MISP_BASE_URL=.*|MISP_BASE_URL=${MISP_URL}|" .env
else
    echo "MISP_BASE_URL=${MISP_URL}" >> .env
fi
echo -e "${CYAN}   [ENV]${NC} MISP_BASE_URL=${MISP_URL}"

if grep -q "^HOST_IP=" .env; then
    sed -i "s|^HOST_IP=.*|HOST_IP=${HOST_IP}|" .env
else
    echo "HOST_IP=${HOST_IP}" >> .env
fi
echo -e "${CYAN}   [ENV]${NC} HOST_IP=${HOST_IP}"

# Generate YETI secret key
if ! grep -q "^YETI_AUTH_SECRET_KEY=" .env; then
    SECRET_KEY=$(openssl rand -hex 64)
    echo "YETI_AUTH_SECRET_KEY=${SECRET_KEY}" >> .env
    echo -e "${CYAN}   [ENV]${NC} Generated YETI_AUTH_SECRET_KEY"
fi
echo -e "${GREEN}✅ Environment configured${NC}"

echo ""
echo -e "${BLUE}🔍 Step 2.4: Network Interface Detection${NC}"

# Detect interface
SURICATA_IFACE=$(ip route | awk '/^default/ && !found {print $5; found=1}')
if [ -z "$SURICATA_IFACE" ]; then
    SURICATA_IFACE=$(ip link show | grep -E '^[0-9]+:' | grep -v lo | grep 'state UP' | awk -F': ' '{print $2}' | head -1)
fi
if [ -z "$SURICATA_IFACE" ]; then
    SURICATA_IFACE=$(ip a | grep 'state UP' | grep -v lo | awk -F: '{print $2}' | head -1 | xargs)
fi

if [ -z "$SURICATA_IFACE" ]; then
    echo -e "${RED}❌ Could not detect network interface${NC}"
    exit 1
fi

echo -e "${GREEN}✅ Detected interface: $SURICATA_IFACE${NC}"

# Update .env
if grep -q "^SURICATA_INT=" .env; then
    sed -i "s/^SURICATA_INT=.*/SURICATA_INT=$SURICATA_IFACE/" .env
else
    echo "SURICATA_INT=$SURICATA_IFACE" >> .env
fi
echo -e "${CYAN}   [ENV]${NC} SURICATA_INT=$SURICATA_IFACE"

echo ""
echo -e "${BLUE}📦 Step 2.5: Suricata Rules${NC}"
mkdir -p ./suricata/rules

if ! compgen -G "suricata/rules/*.rules" >/dev/null; then
    mkdir -p suricata/rules
    archive=$(mktemp)
    trap 'rm -f -- "$archive"' EXIT
    curl -fsSL https://rules.emergingthreats.net/open/suricata-6.0/emerging.rules.tar.gz -o "$archive"
    tar -xzf "$archive" -C suricata/rules --strip-components=1
fi
for config in classification.config reference.config; do
    if [[ ! -s suricata/$config ]]; then
        curl -fsSL "https://raw.githubusercontent.com/OISF/suricata/master/etc/$config" -o "suricata/$config"
    fi
done
[[ -f caldera/Dockerfile ]] || { echo "Full stack requires a pre-provisioned caldera build context." >&2; exit 1; }
sudo docker compose config --quiet
certs=wazuh/config/wazuh_indexer_ssl_certs
if [[ ! -e $certs/root-ca.pem ]]; then
    sudo docker compose run --rm generator
fi
for cert in root-ca root-ca-manager admin admin-key wazuh.manager wazuh.manager-key wazuh.indexer wazuh.indexer-key wazuh.dashboard wazuh.dashboard-key; do
    sudo test -s "$certs/$cert.pem" && sudo test -f "$certs/$cert.pem" || {
        echo "Missing certificate file $cert.pem. Check the generator output before retrying." >&2
        exit 1
    }
done
echo ""
echo -e "${BLUE}📥 Step 2.9: Downloading Agent Binaries & Packages${NC}"
echo -e "${CYAN}   [AGENTS]${NC} Downloading Velociraptor and Wazuh agents for deployment..."
echo -e "${CYAN}   [INFO]${NC} This enables users to deploy agents from the portal"

# Velociraptor
if [ -f "velociraptor/agents/download-binaries.sh" ]; then
    echo -e "${CYAN}   [VELOCIRAPTOR]${NC} Downloading binaries..."
    if bash velociraptor/agents/download-binaries.sh 2>&1 | while read line; do echo -e "${CYAN}   [VELOCI]${NC} $line"; done; then
        echo -e "${GREEN}   ✅ Velociraptor binaries downloaded${NC}"
    else
        echo -e "${YELLOW}   ⚠️  Velociraptor download failed${NC}"
    fi
else
    echo -e "${YELLOW}   ⚠️  Velociraptor download script not found${NC}"
fi

# Wazuh
if [ -f "wazuh/agents/download-packages.sh" ]; then
    echo -e "${CYAN}   [WAZUH]${NC} Downloading packages..."
    if bash wazuh/agents/download-packages.sh 2>&1 | while read line; do echo -e "${CYAN}   [WAZUH]${NC} $line"; done; then
        echo -e "${GREEN}   ✅ Wazuh packages downloaded${NC}"
    else
        echo -e "${YELLOW}   ⚠️  Wazuh download failed${NC}"
    fi
else
    echo -e "${YELLOW}   ⚠️  Wazuh download script not found${NC}"
fi

# Fleet
if [ -f "fleet/agents/download-packages.sh" ]; then
    echo -e "${CYAN}   [FLEET]${NC} Downloading osquery packages..."
    if bash fleet/agents/download-packages.sh 2>&1 | while read line; do echo -e "${CYAN}   [FLEET]${NC} $line"; done; then
        echo -e "${GREEN}   ✅ Fleet osquery packages downloaded${NC}"
    else
        echo -e "${YELLOW}   ⚠️  Fleet download failed${NC}"
    fi
else
    echo -e "${YELLOW}   ⚠️  Fleet download script not found${NC}"
fi

echo "Agent package checks completed. Review any download warnings above."

sudo docker compose up --build -d

echo ""
echo -e "${CYAN}   [WAIT]${NC} Waiting for containers to initialize (60 seconds)..."
for i in {60..1}; do
    echo -ne "\r${CYAN}   [WAIT]${NC} $i seconds remaining...   "
    sleep 1
done
echo ""
echo ""

echo -e "${BLUE}🔧 Step 2.12: Fleet Database Configuration${NC}"
show_progress "Configuring Fleet database (2-3 minutes)..."
echo ""
timeout 600 sudo docker compose run --rm --no-deps --entrypoint fleet fleet-server prepare db
sudo docker compose up -d fleet-server
echo -e "${BLUE}🔐 Step 2.12a: Fleet Enrollment Secret Configuration${NC}"
if [ -f "fleet/configure-fleet-secret.sh" ]; then
    echo -e "${CYAN}   [FLEET]${NC} Generating and configuring enrollment secret..."
    if bash fleet/configure-fleet-secret.sh 2>&1 | while read line; do echo -e "${CYAN}   [FLEET]${NC} $line"; done; then
        echo -e "${GREEN}✅ Fleet enrollment secret configured${NC}"
        echo -e "${CYAN}   [INFO]${NC} Portal will automatically use this for agent deployment"
    else
        echo -e "${YELLOW}⚠️  Fleet secret configuration had warnings (non-critical)${NC}"
    fi
else
    echo -e "${YELLOW}⚠️  Fleet secret configuration script not found${NC}"
fi

# Verify only services belonging to this project. Exclude one-shot initialization.
services=$(sudo docker compose config --services)
for attempt in {1..60}; do
    missing=()
    while IFS= read -r service; do
        case "$service" in generator|opensearch-init) continue ;; esac
        id=$(sudo docker compose ps -q "$service")
        if [[ -z "$id" ]]; then
            missing+=("$service")
            continue
        fi
        status=$(sudo docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$id")
        case "$status" in healthy|running) ;; *) missing+=("$service") ;; esac
    done <<< "$services"
    if (( ${#missing[@]} == 0 )); then
        echo "Project containers are running. Check the application endpoints before using the lab."
        exit 0
    fi
    sleep 5
done
echo "Services not ready: ${missing[*]}" >&2
exit 1
