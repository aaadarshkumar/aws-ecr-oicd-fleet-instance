#!/bin/sh

# Chrome Cloud Management Enrollment Token
TOKEN='$FLEET_SECRET_CHROME_TOKEN'
TARGET_DIR="/Library/Google/Chrome"
TOKEN_FILE="$TARGET_DIR/CloudManagementEnrollmentToken"
OPTIONS_FILE="$TARGET_DIR/CloudManagementEnrollmentOptions"

# Set to "false" to allow Chrome to launch even if enrollment fails
MANDATORY="false"

echo "📁 Ensuring Chrome directory exists..."
sudo mkdir -p "$TARGET_DIR" || {
  echo "❌ Failed to create directory $TARGET_DIR"
  exit 1
}

echo "🔑 Writing token to $TOKEN_FILE..."
echo "$TOKEN" | sudo tee "$TOKEN_FILE" >/dev/null || {
  echo "❌ Failed to write token."
  exit 1
}

if [ "$MANDATORY" = "true" ]; then
  echo "🚫 Creating mandatory enrollment file..."
  echo "Mandatory" | sudo tee "$OPTIONS_FILE" >/dev/null || {
    echo "❌ Failed to write mandatory options file."
    exit 1
  }
else
  echo "ℹ️ Mandatory enrollment is disabled. Chrome will start even if enrollment fails."
fi

# Set permissions
sudo chmod 644 "$TOKEN_FILE"
[ "$MANDATORY" = "true" ] && sudo chmod 644 "$OPTIONS_FILE"

# Verify
if [ "$(cat "$TOKEN_FILE")" = "$TOKEN" ]; then
  echo "✅ Chrome Cloud Management token deployed successfully."
else
  echo "❌ Token verification failed."
  exit 1
fi

