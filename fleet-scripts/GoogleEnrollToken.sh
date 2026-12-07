#!/bin/sh

# Token value
TOKEN='$FLEET_SECRET_CHROME_TOKEN'
TOKEN_DIR="/etc/opt/chrome/policies/enrollment"
TOKEN_FILE="$TOKEN_DIR/CloudManagementEnrollmentToken"

# Create directory and write token using root privileges
mkdir -p "$TOKEN_DIR" && \
echo "$TOKEN" > "$TOKEN_FILE" && \
chmod 644 "$TOKEN_FILE"

# Confirm
if [ "$(cat "$TOKEN_FILE")" = "$TOKEN" ]; then
  echo "✅ Chrome Cloud Management token deployed successfully."
else
  echo "❌ Failed to deploy token."
  exit 1
fi

