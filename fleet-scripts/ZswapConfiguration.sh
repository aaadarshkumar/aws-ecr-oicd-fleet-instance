#!/bin/sh

set -e

echo "Checking for ZRAM configuration..."
if [ -d "/etc/systemd/zram-generator.conf.d" ] || systemctl | grep -q zram; then
    echo "Disabling and removing ZRAM..."

    # Disable and turn off any active ZRAM swap
    sudo swapoff /dev/zram0 || true
    sudo swapoff -a

    # Stop and disable zram-config service if exists
    sudo systemctl disable --now zram-config.service || true
    sudo systemctl stop systemd-zram-setup@zram0.service || true

    # Remove zram-generator configuration files
    sudo rm -f /etc/systemd/zram-generator.conf.d/*.conf

    # Re-exec systemd to apply changes
    sudo systemctl daemon-reexec

    echo "ZRAM services stopped and config removed."
else
    echo "ZRAM not configured or already removed. Skipping removal."
fi

echo ""
echo "Ensuring an 8GB swap file exists..."
if [ ! -f /swapfile ]; then
    echo "Creating 16GB swap file..."
    sudo fallocate -l 16G /swapfile
    sudo chmod 600 /swapfile
    sudo mkswap /swapfile
    sudo swapon /swapfile
    echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
    echo "Swap file created and activated."
else
    echo "Swap file already exists. Skipping creation."
fi

echo ""
echo "Configuring ZSWAP with zstd + z3fold..."

GRUB_CONFIG="/etc/default/grub"
ZSWAP_PARAMS="zswap.enabled=1 zswap.compressor=zstd zswap.zpool=z3fold"

# Remove any existing zswap.* entries to avoid duplication
sudo sed -i 's/\bzswap\.[^ ]*//g' $GRUB_CONFIG

# Append the new ZSWAP params
if grep -q 'GRUB_CMDLINE_LINUX_DEFAULT=' "$GRUB_CONFIG"; then
    sudo sed -i "s/GRUB_CMDLINE_LINUX_DEFAULT=\"\(.*\)\"/GRUB_CMDLINE_LINUX_DEFAULT=\"\1 $ZSWAP_PARAMS\"/" "$GRUB_CONFIG"
else
    echo "GRUB_CMDLINE_LINUX_DEFAULT=\"$ZSWAP_PARAMS\"" | sudo tee -a "$GRUB_CONFIG"
fi

echo "ZSWAP parameters added to GRUB."
sudo update-grub

echo ""
echo "Forcing early load of z3fold via initramfs..."
echo "z3fold" | sudo tee /etc/initramfs-tools/modules > /dev/null
sudo update-initramfs -u -k all
echo "initramfs updated with z3fold module."

echo ""
echo "Setup complete! Please reboot your system to activate ZSWAP with z3fold."
echo "After reboot, run: dmesg | grep zswap"

