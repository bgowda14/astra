#!/bin/bash
# M7: installs what the camera needs on the laptop. Run once with sudo:
#   sudo ~/astra/server/deploy/setup-camera.sh
# - Docker + compose (runs Frigate, the person/cat detector)
# - ffmpeg (cuts and checks clips)
# - lets your user run Docker and use the Intel GPU for detection
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "Run with sudo: sudo $0" >&2
  exit 1
fi
USER_NAME="${SUDO_USER:?run with sudo from your own account}"

echo "→ Installing Docker, compose and ffmpeg (Ubuntu packages)…"
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker.io docker-compose-v2 ffmpeg >/dev/null

echo "→ Starting Docker at boot…"
systemctl enable --now docker >/dev/null

echo "→ Letting $USER_NAME run Docker and use the GPU…"
usermod -aG docker,video,render "$USER_NAME"

echo
docker --version
docker compose version
ffmpeg -version | head -1
echo
echo "Done. Log out and back in (or reboot) once so the new groups apply."
