#!/usr/bin/env bash
# One-time setup, run ON THE SERVER with sudo:
#   sudo ~/astra/server/deploy/setup-astra-home.sh
#
# The building Wi-Fi blocks devices from talking to each other, so the laptop
# gets internet over Ethernet (eno1) and turns its Wi-Fi (wlo1) into a private
# 2.4 GHz network, "Astra Home", for the WiZ bulbs and the Tapo camera.
# The laptop shares its internet with that network (NetworkManager "shared").
set -euo pipefail
OWNER="${SUDO_USER:?run with sudo from your own account}"
SSID="Astra Home"
PWFILE=/home/$OWNER/astra-data/astra-home-wifi.txt

[ "$EUID" -eq 0 ] || { echo "Please run with sudo."; exit 1; }

# Safety: never take the Wi-Fi away unless Ethernet has internet.
if ! ping -c 2 -W 2 -I eno1 1.1.1.1 >/dev/null 2>&1; then
  echo "Ethernet (eno1) has no internet. Not touching the Wi-Fi. Check the cable."
  exit 2
fi

PW=$(cat "$PWFILE")
if ! nmcli -t connection show "$SSID" >/dev/null 2>&1; then
  nmcli connection add type wifi ifname wlo1 con-name "$SSID" autoconnect yes \
    connection.autoconnect-priority 10 ssid "$SSID" \
    802-11-wireless.mode ap 802-11-wireless.band bg 802-11-wireless.channel 6 \
    ipv4.method shared ipv6.method ignore \
    wifi-sec.key-mgmt wpa-psk wifi-sec.proto rsn wifi-sec.pairwise ccmp wifi-sec.group ccmp \
    wifi-sec.psk "$PW"
  echo "Created the '$SSID' network."
fi
# Another Wi-Fi shouldn't grab the card back after a reboot: name it in OTHER_WIFI.
[ -n "${OTHER_WIFI:-}" ] && nmcli connection modify "$OTHER_WIFI" connection.autoconnect no 2>/dev/null || true

# Firewall: allow devices on Astra Home to reach the laptop (address handout,
# light replies) and the internet through it. Nothing else changes.
if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
  ufw allow in on wlo1 comment "Astra Home devices" >/dev/null
  ufw route allow in on wlo1 out on eno1 comment "Astra Home internet" >/dev/null
  echo "Firewall: Astra Home devices allowed."
fi

# Switch over in the background so this session can end cleanly first.
nohup sh -c "sleep 3; nmcli connection up '$SSID'" >/tmp/astra-home-up.log 2>&1 &
echo
echo "Switching the laptop's Wi-Fi to '$SSID' in 3 seconds."
echo "Wi-Fi name:     $SSID   (2.4 GHz)"
echo "Wi-Fi password: $PW"
