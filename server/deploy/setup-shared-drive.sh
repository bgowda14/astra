#!/bin/bash
# The Astra shared drive: ~/AstraDrive on the laptop, opened from the iPhone
# (Files app) and the Mac (Finder) over Tailscale, like Dropbox.
#   sudo ~/astra/server/deploy/setup-shared-drive.sh
# - Samba (SMB) listens ONLY on Tailscale (and this laptop), never on the
#   building network or Astra Home.
# - One share, "Astra", for your Linux user, with a drive password you choose
#   at the end (typed here, stored only by Samba).
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "Run with sudo: sudo $0" >&2
  exit 1
fi
USER_NAME="${SUDO_USER:?run with sudo from your own account}"
HOME_DIR="$(getent passwd "$USER_NAME" | cut -d: -f6)"
DRIVE="$HOME_DIR/AstraDrive"
# Samba skips the tailscale0 interface (a point-to-point /32), so it listens
# on the laptop's Tailscale address itself.
TS_IP="$(tailscale ip -4 | head -1)"
[ -n "$TS_IP" ] || { echo "Tailscale isn't up; start it first." >&2; exit 1; }

echo "→ Installing Samba…"
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq samba >/dev/null

echo "→ Creating $DRIVE…"
sudo -u "$USER_NAME" mkdir -p "$DRIVE/Cat Recordings"

echo "→ Writing /etc/samba/smb.conf (old one kept as smb.conf.before-astra)…"
[ -f /etc/samba/smb.conf.before-astra ] || cp /etc/samba/smb.conf /etc/samba/smb.conf.before-astra
cat > /etc/samba/smb.conf <<EOF
[global]
   server string = Astra
   workgroup = WORKGROUP
   server role = standalone server
   # Tailscale only (plus this laptop). Samba can't bind to Tailscale's
   # interface, so it listens normally and is locked down by this allow list
   # and the firewall (port 445 open on tailscale0 only).
   interfaces = 127.0.0.1 $TS_IP
   bind interfaces only = no
   hosts allow = 127.0.0.1 100.64.0.0/10 fd7a:115c:a1e0::/48
   hosts deny = 0.0.0.0/0
   map to guest = never
   server min protocol = SMB3
   disable netbios = yes
   smb ports = 445
   load printers = no
   printing = bsd
   printcap name = /dev/null
   # Plays nicely with Finder and the iPhone Files app.
   vfs objects = catia fruit streams_xattr
   fruit:metadata = stream
   fruit:model = MacSamba
   fruit:posix_rename = yes
   fruit:veto_appledouble = no
   fruit:wipe_intentionally_left_blank_rfork = yes
   fruit:delete_empty_adfiles = yes

[Astra]
   path = $DRIVE
   valid users = $USER_NAME
   force user = $USER_NAME
   read only = no
   browseable = yes
   create mask = 0644
   directory mask = 0755
EOF
testparm -s >/dev/null

echo "→ Starting the drive at boot…"
systemctl disable --now nmbd >/dev/null 2>&1 || true
systemctl enable --now smbd >/dev/null
# Tailscale may come up after Samba at boot; restart Samba once it has.
mkdir -p /etc/systemd/system/smbd.service.d
cat > /etc/systemd/system/smbd.service.d/astra-tailscale.conf <<'EOF'
[Unit]
After=tailscaled.service
Wants=tailscaled.service
[Service]
ExecStartPre=/bin/sh -c 'for i in $(seq 30); do ip -4 addr show tailscale0 | grep -q inet && exit 0; sleep 2; done; exit 0'
EOF
systemctl daemon-reload
systemctl restart smbd

if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
  echo "→ Opening the firewall for the drive on Tailscale only…"
  ufw allow in on tailscale0 to any port 445 proto tcp comment "Astra drive (Tailscale)" >/dev/null
fi

echo
echo "Now choose the drive password (you'll type it once on your iPhone and Mac)."
echo "It can differ from your laptop login password."
smbpasswd -a "$USER_NAME"
smbpasswd -e "$USER_NAME" >/dev/null

echo
echo "Done. Connect to:  smb://$(tailscale ip -4 2>/dev/null | head -n 1)/Astra   (user: $USER_NAME)"
