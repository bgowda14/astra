#!/bin/bash
# Camera network cutoff: at HOME the laptop (Astra Home's router) drops every
# packet from the Tapo camera, so nothing it sees can reach the Tapo app, the
# cloud, Frigate or anyone. Astra unblocks it at AWAY / for live view.
#   sudo ~/astra/server/deploy/setup-camera-cutoff.sh
# Installs:
#   /usr/local/sbin/astra-camera-net  block | unblock | status   (the only thing Astra may run as root)
#   /etc/sudoers.d/astra-camera        lets your user run just that helper without a password
#   astra-camera-block.service         blocks the camera at every boot (private by default)
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run with sudo: sudo $0" >&2; exit 1; }
USER_NAME="${SUDO_USER:?run with sudo from your own account}"
CAMERA_MAC="${CAMERA_MAC:?run as: sudo CAMERA_MAC=<the camera hardware address> $0}"

cat > /usr/local/sbin/astra-camera-net <<EOF
#!/bin/sh
# Blocks or unblocks the Tapo camera (by its hardware address) on Astra Home.
MAC="$CAMERA_MAC"
rules() {   # \$1 = -I (add) or -D (remove)
  for t in iptables ip6tables; do
    \$t \$1 FORWARD -m mac --mac-source "\$MAC" -j DROP 2>/dev/null
    \$t \$1 INPUT -m mac --mac-source "\$MAC" -j DROP 2>/dev/null
  done
  # Keep its address lease (DHCP, no video) so it's back instantly when unblocked.
  iptables \$1 INPUT -m mac --mac-source "\$MAC" -p udp --dport 67 -j ACCEPT 2>/dev/null
}
blocked() { iptables -C INPUT -m mac --mac-source "\$MAC" -j DROP 2>/dev/null; }
case "\$1" in
  block)   blocked || rules -I; echo blocked ;;
  unblock) while blocked; do rules -D; done; echo open ;;
  status)  blocked && echo blocked || echo open ;;
  *) echo "usage: astra-camera-net block|unblock|status" >&2; exit 2 ;;
esac
EOF
chown root:root /usr/local/sbin/astra-camera-net
chmod 755 /usr/local/sbin/astra-camera-net

cat > /etc/sudoers.d/astra-camera <<EOF
# Astra may block/unblock the camera (nothing else) without a password.
$USER_NAME ALL=(root) NOPASSWD: /usr/local/sbin/astra-camera-net
EOF
chmod 440 /etc/sudoers.d/astra-camera
visudo -cf /etc/sudoers.d/astra-camera >/dev/null

cat > /etc/systemd/system/astra-camera-block.service <<EOF
[Unit]
Description=Astra: camera private (blocked) by default at boot
After=network-pre.target
Wants=network-pre.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/astra-camera-net block
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable astra-camera-block >/dev/null
/usr/local/sbin/astra-camera-net block >/dev/null

echo "Done. The camera is cut off now; Astra opens it when you say you're heading out."
sudo -u "$USER_NAME" sudo -n /usr/local/sbin/astra-camera-net status
