#!/bin/sh

set -e

if [ "$(id -u)" -ne 0 ]; then
  echo "This script must be run as root. Try using sudo."
  exit 1
fi

DOWNLOAD_URL="https://dl.google.com/dl/secureconnect/install/mac/EndpointVerification.dmg"
DMG_NAME="/tmp/EndpointVerification.dmg"
MOUNT_POINT="/Volumes/EndpointVerification"
PKG_NAME="EndpointVerification.pkg"

echo "Downloading Endpoint Verification installer..."
curl -L -o "$DMG_NAME" "$DOWNLOAD_URL"

if ! hdiutil imageinfo "$DMG_NAME" >/dev/null 2>&1; then
  echo "Downloaded file is not a valid DMG. Aborting."
  rm -f "$DMG_NAME"
  exit 1
fi

echo "Mounting $DMG_NAME..."
hdiutil attach "$DMG_NAME" -mountpoint "$MOUNT_POINT" -nobrowse -quiet

if [ ! -f "$MOUNT_POINT/$PKG_NAME" ]; then
  echo "Error: $PKG_NAME not found in mounted DMG."
  hdiutil detach "$MOUNT_POINT" -quiet || true
  rm -f "$DMG_NAME"
  exit 1
fi

echo "Installing $PKG_NAME..."
installer -pkg "$MOUNT_POINT/$PKG_NAME" -target /

echo "Cleaning up..."
hdiutil detach "$MOUNT_POINT" -quiet
rm -f "$DMG_NAME"

echo "✅ Google Endpoint Verification installation complete."

