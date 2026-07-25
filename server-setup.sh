# Install openssh
sudo apt update
sudo apt install openssh-server

# Set active and starts on startup
sudo systemctl enable ssh
sudo systemctl start ssh


# Install tailscale (some manual linking required here)
curl -fsSL https://tailscale.com/install.sh | sh
sudo tailscale up

# Mask powering off
sudo systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target

# Disable lid poweroff
sudo nano /etc/systemd/logind.conf

# Switch these fields
# HandleLidSwitch=ignore
# HandleLidSwitchExternalPower=ignore
# HandleLidSwitchDocked=ignore

# Apply changes
sudo systemctl restart systemd-logind
