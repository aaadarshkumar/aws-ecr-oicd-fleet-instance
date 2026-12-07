#!/bin/zsh
set -e

# --- Secrets substituted by Fleet ---
CF_ID="$FLEET_SECRET_WAZUH_CF_CLIENT_ID"
CF_SECRET="$FLEET_SECRET_WAZUH_CF_CLIENT_SECRET"
REG_PASS="$FLEET_SECRET_WAZUH_REGISTRATION_PASSWORD"

# --- Common Variables ---
AGENT_HOST="wazuh-agent.rubico.tech"
ENROLL_HOST="wazuh-enroll.rubico.tech"
CF_VERSION="2026.9.3"
WAZUH_VERSION="4.14.6"
WRAPPER="/usr/local/libexec/wazuh-cf.sh"
LABEL_PREFIX="com.rubico.wazuh-cf"

# Detect Architecture
ARCH="amd64"
PKG_ARCH="intel64"
if [[ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" == "1" ]]; then
  ARCH="arm64"
  PKG_ARCH="arm64"
fi

HOST_NAME="$(scutil --get LocalHostName 2>/dev/null || hostname -s)"

echo "=== Step 1: Writing Environment & Configuration Files ==="
mkdir -p /etc/cloudflared /usr/local/libexec /Library/LaunchDaemons

# 1.1 Write Environment File
cat <<EOF > /etc/cloudflared/wazuh.env
TUNNEL_SERVICE_TOKEN_ID=${CF_ID}
TUNNEL_SERVICE_TOKEN_SECRET=${CF_SECRET}
EOF
chmod 600 /etc/cloudflared/wazuh.env

# 1.2 Write Wrapper Script
cat <<'EOF' > "$WRAPPER"
#!/bin/sh
set -a; . /etc/cloudflared/wazuh.env; set +a
exec /usr/local/bin/cloudflared access tcp --hostname "$1" --url "127.0.0.1:$2"
EOF
chmod 755 "$WRAPPER"

# 1.3 Write Plist Files
write_plist() {
  local role="$1" host="$2" port="$3"
  local label="${LABEL_PREFIX}-${role}"
  local plist="/Library/LaunchDaemons/${label}.plist"
  cat <<EOF > "$plist"
<plist version="1.0">
<dict>
  <key>Label</key><string>${label}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${WRAPPER}</string>
    <string>${host}</string>
    <string>${port}</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
</dict>
</plist>
EOF
  chmod 644 "$plist"
}

write_plist "agent" "$AGENT_HOST" "1514"
write_plist "enroll" "$ENROLL_HOST" "1515"
echo "Step 1 complete."

echo "=== Step 2: Installing Cloudflared & Starting Daemons ==="
CF_BIN="/usr/local/bin/cloudflared"
if [[ ! -x "$CF_BIN" ]]; then
  curl -fsSL "https://github.com/cloudflare/cloudflared/releases/download/${CF_VERSION}/cloudflared-darwin-${ARCH}.tgz" -o /tmp/cf.tgz
  tar -xzf /tmp/cf.tgz -C /tmp
  mkdir -p /usr/local/bin
  install -m 755 /tmp/cloudflared "$CF_BIN"
  rm -f /tmp/cf.tgz /tmp/cloudflared
fi

# Bootstrap launchd jobs
for role in agent enroll; do
  label="${LABEL_PREFIX}-${role}"
  plist="/Library/LaunchDaemons/${label}.plist"
  launchctl bootout "system/${label}" 2>/dev/null || true
  launchctl bootstrap system "$plist"
  launchctl enable "system/${label}"
done
echo "Step 2 complete."

echo "=== Step 3: Installing Wazuh Agent & Registering ==="
cat <<EOF > /tmp/wazuh_envs
WAZUH_MANAGER='127.0.0.1'
WAZUH_REGISTRATION_SERVER='127.0.0.1'
WAZUH_AGENT_NAME='${HOST_NAME}'
WAZUH_REGISTRATION_PASSWORD='${REG_PASS}'
EOF

URL="https://packages.wazuh.com/4.x/macos/wazuh-agent-${WAZUH_VERSION}-1.${PKG_ARCH}.pkg"
curl -fsSL "$URL" -o /tmp/wazuh-agent.pkg

installer -pkg /tmp/wazuh-agent.pkg -target / >/dev/null
rm -f /tmp/wazuh-agent.pkg /tmp/wazuh_envs

# Start Wazuh Control
/Library/Ossec/bin/wazuh-control start >/dev/null 2>&1 || true
echo "Step 3 complete. Deployment finished successfully for '${HOST_NAME}'."
