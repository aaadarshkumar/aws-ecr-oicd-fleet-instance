clamav_installation() {
    echo -e "${YELLOW}Checking ClamAV installation...${NC}"

    if ! is_installed clamav; then
        echo -e "${YELLOW}Installing ClamAV...${NC}"
        sudo apt-get install -y clamav clamav-daemon clamtk
    else
        echo -e "${GREEN}ClamAV already installed.${NC}"
    fi

    if systemctl is-active --quiet clamav-daemon; then
        echo -e "${GREEN}ClamAV Daemon is already running.${NC}"
    else
        echo -e "${YELLOW}Starting ClamAV Daemon...${NC}"
            for service in clamav-daemon clamav-freshclam; do
                sudo systemctl enable "$service"
                sudo systemctl start "$service"
            done
    fi

    sudo freshclam || true

    if ! grep -q "OnAccessMountPath /home" /etc/clamav/clamd.conf; then
        sudo sed -i 's/# ScanOnAccess yes/ScanOnAccess yes/' /etc/clamav/clamd.conf
        sudo sed -i '/OnAccessMountPath/d' /etc/clamav/clamd.conf
        echo "OnAccessMountPath /home" | sudo tee -a /etc/clamav/clamd.conf
        echo -e "${GREEN}ClamAV On-Access scanning configured.${NC}"
    fi
}

clamav_installation
