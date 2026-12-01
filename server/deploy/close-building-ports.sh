#!/bin/bash
# Blocks the building network (wired eno1) from SSH, the shared drive, remote
# desktop and Astra. Tailscale, Astra Home and everything else are untouched.
# Installs a small boot service so the block comes back after every restart.
set -e
cat > /usr/local/sbin/astra-building-block <<"INNER"
#!/bin/sh
PORTS=22,445,3389,8000
for t in iptables ip6tables; do
  $t -D INPUT -i eno1 -p tcp -m multiport --dports $PORTS -j DROP 2>/dev/null || true
  $t -I INPUT 1 -i eno1 -p tcp -m multiport --dports $PORTS -j DROP
done
INNER
chmod 755 /usr/local/sbin/astra-building-block
cat > /etc/systemd/system/astra-building-block.service <<"INNER"
[Unit]
Description=Astra: block the building network from SSH, drive, RDP and Astra
After=network-pre.target
Wants=network-pre.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/astra-building-block
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
INNER
systemctl daemon-reload
systemctl enable --now astra-building-block >/dev/null
systemctl restart astra-building-block
echo "Done. The building network can no longer reach SSH (22), the drive (445), remote desktop (3389) or Astra (8000)."
