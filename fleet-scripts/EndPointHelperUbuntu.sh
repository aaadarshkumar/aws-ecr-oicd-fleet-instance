#!/bin/sh

# Check if running as root
if [ "$(id -u)" -ne 0 ]; then
  echo "This script must be run as root. Try using sudo."
  exit 1
fi

# Add the endpoint-verification package source
echo "Adding Google Endpoint Verification package source..."
echo "deb https://packages.cloud.google.com/apt endpoint-verification main" | tee -a /etc/apt/sources.list.d/endpoint-verification.list

# Import the Google public GPG key
echo "Importing Google public GPG key..."
curl -s https://packages.cloud.google.com/apt/doc/apt-key.gpg | apt-key add -

# Update package list
echo "Updating package list..."
apt-get update

# Install endpoint-verification
echo "Installing endpoint-verification..."
apt-get install -y endpoint-verification

echo "Installation complete."

