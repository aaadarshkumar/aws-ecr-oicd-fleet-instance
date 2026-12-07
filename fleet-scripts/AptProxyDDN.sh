#!/bin/sh

TARGET_FILE="/etc/NetworkManager/dispatcher.d/90-apt-proxy-by-ssid-and-subnet"

cat << 'EOF' | sudo tee "$TARGET_FILE" >/dev/null
#!/bin/sh

IFACE="$1"
ACTION="$2"
APT_PROXY_FILE="/etc/apt/apt.conf.d/00aptproxy"
PROXY_URL="Acquire::http::Proxy \"http://192.168.10.250:3142/\";"
SSID_MAIN="RubicoMain"
SSID_BACKUP="RubicoBackup"

log() { logger -t apt-proxy-debug "$1"; }

[ "$ACTION" = "up" ] || exit 0

log "=== Dispatcher started for $IFACE with action $ACTION ==="

SSID="$(iwgetid -r 2>/dev/null)"
IP_CIDR="$(ip -4 -o addr show dev "$IFACE" 2>/dev/null | awk '{print $4; exit}')"
IP="${IP_CIDR%/*}"

log "Detected SSID: $SSID"
log "Detected IP_CIDR: $IP_CIDR"

OCTETS="$(echo "$IP" | cut -d. -f1-3)"
log "Detected subnet prefix: $OCTETS"

if [ "$SSID" = "$SSID_MAIN" ] || [ "$SSID" = "$SSID_BACKUP" ]; then
    if [ "$OCTETS" = "192.168.10" ] || [ "$OCTETS" = "192.168.11" ]; then
        echo "$PROXY_URL" | tee "$APT_PROXY_FILE" >/dev/null 2>&1
        log "Proxy enabled for SSID=$SSID, subnet=$OCTETS — wrote $APT_PROXY_FILE"
        exit 0
    fi
fi

if [ -f "$APT_PROXY_FILE" ]; then
    rm -f "$APT_PROXY_FILE"
    log "Proxy removed — no matching SSID/subnet (SSID=$SSID, subnet=$OCTETS)"
else
    log "No proxy file to remove — conditions not met (SSID=$SSID, subnet=$OCTETS)"
fi

exit 0
EOF

# Set correct permissions
sudo chmod 755 "$TARGET_FILE"
sudo chown root:root "$TARGET_FILE"

logger -t fleet-deploy "APT proxy dispatcher installed at $TARGET_FILE and made executable"

