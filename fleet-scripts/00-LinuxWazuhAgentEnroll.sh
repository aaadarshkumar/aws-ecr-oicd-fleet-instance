#!/usr/bin/env bash
set -euo pipefail

# --- Color Definitions ---
GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m' # No Color

print_step() {
    echo -e "\n${CYAN}=====================================================${NC}"
    echo -e "${GREEN} $1${NC}"
    echo -e "${CYAN}=====================================================${NC}"
}

print_info() {
    echo -e "${YELLOW}➜ $1${NC}"
}

# 1. Purge legacy/broken Wazuh installations if required
print_step "1. Checking Existing Wazuh Agent Installation"
if dpkg -l | grep -q wazuh-agent || [ -d /var/ossec ]; then
    print_info "Cleaning up old/existing Wazuh agent installation..."
    sudo systemctl stop wazuh-agent >/dev/null 2>&1 || true
    sudo systemctl disable wazuh-agent >/dev/null 2>&1 || true
    sudo apt purge -y wazuh-agent >/dev/null 2>&1 || true
    sudo rm -rf /var/ossec
    sudo rm -f /etc/apt/sources.list.d/wazuh.list
    sudo rm -f /usr/share/keyrings/wazuh.gpg
    sudo apt update -y >/dev/null 2>&1
else
    print_info "No legacy Wazuh installation found. Moving forward."
fi

# 2. Cloudflared Installation
print_step "2. Checking Cloudflared Package"
if ! command -v cloudflared >/dev/null 2>&1; then
    print_info "Cloudflared not found. Installing..."
    sudo mkdir -p --mode=0755 /usr/share/keyrings
    curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg | sudo tee /usr/share/keyrings/cloudflare-main.gpg >/dev/null 2>&1
    echo 'deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main' | sudo tee /etc/apt/sources.list.d/cloudflared.list >/dev/null 2>&1
    sudo apt-get update -y >/dev/null 2>&1
    sudo apt-get install -y cloudflared >/dev/null 2>&1
else
    print_info "Cloudflared is already installed. Skipping package installation."
fi

# 3. Cloudflare Credentials Configuration
print_step "3. Configuring Cloudflare Tunnel Login "
sudo mkdir -p /etc/cloudflared

ENV_FILE="/etc/cloudflared/wazuh.env"
ENV_CONTENT="TUNNEL_SERVICE_TOKEN_ID=${FLEET_SECRET_WAZUH_CF_CLIENT_ID}
TUNNEL_SERVICE_TOKEN_SECRET=${FLEET_SECRET_WAZUH_CF_CLIENT_SECRET}"

if [ ! -f "$ENV_FILE" ] || [ "$(sudo cat "$ENV_FILE")" != "$ENV_CONTENT" ]; then
    print_info "Updating $ENV_FILE..."
    echo "$ENV_CONTENT" | sudo tee "$ENV_FILE" >/dev/null
    sudo chmod 600 "$ENV_FILE"
else
    print_info "Environment Login Up-To-Date !"
fi

# 4. Systemd Tunnel Services Deployment
print_step "4. Deploying Systemd Tunnel Services"
NEED_RELOAD=false

AGENT_SERVICE="/etc/systemd/system/wazuh-cf-agent.service"
AGENT_SERVICE_CONTENT="[Unit]
Description=Cloudflare Access TCP forward for Wazuh agent (port 1514)
After=network-online.target
Wants=network-online.target

[Service]
EnvironmentFile=/etc/cloudflared/wazuh.env
ExecStart=/usr/bin/cloudflared access tcp --hostname wazuh-agent.rubico.tech --url 127.0.0.1:1514
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target"

if [ ! -f "$AGENT_SERVICE" ] || [ "$(sudo cat "$AGENT_SERVICE")" != "$AGENT_SERVICE_CONTENT" ]; then
    print_info "Writing $AGENT_SERVICE..."
    echo "$AGENT_SERVICE_CONTENT" | sudo tee "$AGENT_SERVICE" >/dev/null
    NEED_RELOAD=true
fi

ENROLL_SERVICE="/etc/systemd/system/wazuh-cf-enroll.service"
ENROLL_SERVICE_CONTENT="[Unit]
Description=Cloudflare Access TCP forward for Wazuh enroll (port 1515)
After=network-online.target
Wants=network-online.target

[Service]
EnvironmentFile=/etc/cloudflared/wazuh.env
ExecStart=/usr/bin/cloudflared access tcp --hostname wazuh-enroll.rubico.tech --url 127.0.0.1:1515
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target"

if [ ! -f "$ENROLL_SERVICE" ] || [ "$(sudo cat "$ENROLL_SERVICE")" != "$ENROLL_SERVICE_CONTENT" ]; then
    print_info "Writing $ENROLL_SERVICE..."
    echo "$ENROLL_SERVICE_CONTENT" | sudo tee "$ENROLL_SERVICE" >/dev/null
    NEED_RELOAD=true
fi

if [ "$NEED_RELOAD" = true ]; then
    print_info "Reloading systemd daemon..."
    sudo systemctl daemon-reload >/dev/null 2>&1
fi

sudo systemctl enable --now wazuh-cf-agent wazuh-cf-enroll >/dev/null 2>&1

# 5. Wazuh Agent Download & Installation
DEVICE_HOSTNAME=$(hostname)
print_step "5. Installing Wazuh Agent for Host: ${DEVICE_HOSTNAME}"

if ! dpkg-query -W -f='${Status}' wazuh-agent 2>/dev/null | grep -q "ok installed"; then
    print_info "Downloading and configuring Wazuh Agent v4.14.6..."
    wget -q https://packages.wazuh.com/4.x/apt/pool/main/w/wazuh-agent/wazuh-agent_4.14.6-1_amd64.deb -O ./wazuh-agent_4.14.6-1_amd64.deb
    
    sudo env WAZUH_MANAGER='127.0.0.1' \
             WAZUH_REGISTRATION_PASSWORD="${FLEET_SECRET_WAZUH_REGISTRATION_PASSWORD}" \
             WAZUH_AGENT_NAME="${DEVICE_HOSTNAME}" \
             dpkg -i ./wazuh-agent_4.14.6-1_amd64.deb >/dev/null 2>&1
    rm -f ./wazuh-agent_4.14.6-1_amd64.deb
else
    print_info "Wazuh agent is already installed. Skipping package download."
fi

# 6. Service Management
print_step "6. Ensuring Wazuh Agent Service is Running"
sudo systemctl daemon-reload >/dev/null 2>&1
if ! sudo systemctl is-active --quiet wazuh-agent; then
    print_info "Starting Wazuh Agent service..."
    sudo systemctl enable --now wazuh-agent >/dev/null 2>&1
else
    print_info "Wazuh Agent service is already active."
fi

# 7. Wait & Verification
print_step "7. Waiting 35 seconds for enrollment and server connection..."
sleep 35

print_step "8. Verification: Recent Wazuh Logs (/var/ossec/logs/ossec.log)"
if [ -f /var/ossec/logs/ossec.log ]; then
    sudo grep -E 'Valid key received|Connected to the server|ERROR' /var/ossec/logs/ossec.log | tail || echo "No matching log entries found yet."
else
    echo -e "${RED}Error:${NC} Log file /var/ossec/logs/ossec.log was not created."
fi

echo -e "\n${GREEN}✔ Thanks !${NC}\n"

