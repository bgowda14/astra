#!/usr/bin/env bash
# One-time setup, run ON THE SERVER with sudo:
#   sudo ~/astra/server/deploy/setup-recordings-disk.sh
# Mounts the "Entertainment" NTFS partition read-write at /mnt/entertainment
# on every boot (owned by you), so astra-core can save recordings there.
set -euo pipefail
UUID="${UUID_NTFS:?run as: sudo UUID_NTFS=<partition id from lsblk -f> $0}"
MNT=/mnt/entertainment
OWNER="${SUDO_USER:?run with sudo from your own account}"

[ "$EUID" -eq 0 ] || { echo "Please run with sudo."; exit 1; }
uid=$(id -u "$OWNER"); gid=$(id -g "$OWNER")

mkdir -p "$MNT"
# Release the desktop's read-only automount of the same partition.
umount /media/"$OWNER"/Entertainment 2>/dev/null || true
# A read-only mount left from boot blocks a new one ("already exclusively opened").
umount "$MNT" 2>/dev/null || true

if ! grep -q "$UUID" /etc/fstab; then
  cp /etc/fstab /etc/fstab.bak-astra
  echo "UUID=$UUID $MNT ntfs-3g uid=$uid,gid=$gid,umask=022,windows_names,nofail,x-systemd.device-timeout=10s 0 0" >> /etc/fstab
  echo "Added Entertainment to /etc/fstab (backup at /etc/fstab.bak-astra)."
fi
systemctl daemon-reload
mount "$MNT" 2>&1 || true

if sudo -u "$OWNER" touch "$MNT/.astra-write-test" 2>/dev/null; then
  rm -f "$MNT/.astra-write-test"
  sudo -u "$OWNER" mkdir -p "$MNT/Astra/Recordings"
  echo "OK: $MNT is writable. Recordings go to $MNT/Astra/Recordings"
  sudo -u "$OWNER" systemctl --user restart astra-core 2>/dev/null || true
else
  echo
  echo "Entertainment is still READ-ONLY. Windows left the disk in a 'hibernated'"
  echo "state (Fast Startup). Fix: boot into Windows once, turn off Fast Startup"
  echo "(Control Panel > Power Options > Choose what the power buttons do), then"
  echo "Shut Down. Boot back into Linux and run this script again."
  exit 2
fi
