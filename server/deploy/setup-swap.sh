#!/usr/bin/env bash
# One-time setup, run ON THE SERVER with sudo:
#   sudo ~/astra/server/deploy/setup-swap.sh
# Adds a 4 GB swap file on the SSD: overflow space Linux uses when RAM is full,
# so a memory spike slows things down instead of killing Astra or the cameras.
# swappiness=10 tells Linux to use it only when RAM is really running out.
set -euo pipefail
SIZE="${SWAP_SIZE:-4G}"
FILE=/swapfile
[ "$EUID" -eq 0 ] || { echo "Please run with sudo."; exit 1; }

if swapon --show=NAME --noheadings | grep -qx "$FILE"; then
  echo "Swap is already on:"; swapon --show; exit 0
fi
[ -e "$FILE" ] && { echo "$FILE exists but isn't active. Look at it before re-running."; exit 1; }

fallocate -l "$SIZE" "$FILE"
chmod 600 "$FILE"
mkswap "$FILE" >/dev/null
swapon "$FILE"
if ! grep -q "^$FILE " /etc/fstab; then
  cp /etc/fstab /etc/fstab.bak-astra-swap
  echo "$FILE none swap sw 0 0" >> /etc/fstab
fi
echo "vm.swappiness=10" > /etc/sysctl.d/90-astra-swap.conf
sysctl -q -p /etc/sysctl.d/90-astra-swap.conf
echo "OK: swap is on and will come back after every restart."
free -h
