#!/bin/bash
# Starts (or updates) the camera stack on the laptop: Frigate, Mosquitto, ntfy.
# Runs on the laptop: ~/astra/server/deploy/camera/up.sh
set -euo pipefail
cd "$(dirname "$0")"
export ASTRA_DATA="$HOME/astra-data"
mkdir -p "$ASTRA_DATA"/frigate/{db,media} "$ASTRA_DATA"/ntfy

# The laptop's own addresses come from the server's .env.
setting() { sed -n "s/^$1=//p" ../../.env | tail -n 1; }
export ASTRA_TAILSCALE_IP="$(setting ASTRA_TAILSCALE_IP)"
export ASTRA_CAMERA_HOST="$(setting ASTRA_CAMERA_HOST)"
: "${ASTRA_TAILSCALE_IP:?set ASTRA_TAILSCALE_IP in server/.env}"
: "${ASTRA_CAMERA_HOST:?set ASTRA_CAMERA_HOST in server/.env}"

# Frigate reads the camera login from FRIGATE_* variables. The password goes
# into an RTSP URL, so it must be URL-encoded. Never printed.
python3 - <<'PY'
import os, urllib.parse
home = os.path.expanduser("~/astra-data")
env = dict(l.rstrip("\n").split("=", 1) for l in open(f"{home}/camera.env") if "=" in l)
q = lambda s: urllib.parse.quote(s, safe="")
out = f"{home}/frigate/frigate.env"
fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    f.write(f"FRIGATE_TAPO_USER={q(env['TAPO_USER'])}\n")
    f.write(f"FRIGATE_TAPO_PASS={q(env['TAPO_PASS'])}\n")
    f.write(f"FRIGATE_CAMERA_HOST={os.environ['ASTRA_CAMERA_HOST']}\n")
PY

docker compose -p astra-camera up -d --remove-orphans
docker compose -p astra-camera ps --format "table {{.Name}}\t{{.State}}\t{{.Status}}"
