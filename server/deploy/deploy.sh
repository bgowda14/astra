#!/usr/bin/env bash
# Push astra-core to the home server and restart it.
# Usage: server/deploy/deploy.sh [user@host]
# Without an argument, ASTRA_SSH from deploy/local.env (not in git) is used.
set -euo pipefail
cd "$(dirname "$0")/.."
[ -f deploy/local.env ] && . deploy/local.env
HOST="${1:-${ASTRA_SSH:?give user@host, or set ASTRA_SSH in server/deploy/local.env}}"
COPYFILE_DISABLE=1 tar --no-xattrs --exclude .venv --exclude __pycache__ --exclude .env --exclude .pytest_cache --exclude deploy/local.env -czf - . \
  | ssh "$HOST" 'mkdir -p ~/astra/server && tar -xzf - -C ~/astra/server'
ssh "$HOST" 'set -e
  cd ~/astra/server
  [ -f .env ] || cp .env.example .env
  ~/.local/bin/uv sync --no-dev -q
  mkdir -p ~/.config/systemd/user
  cp deploy/systemd/*.service deploy/systemd/*.timer deploy/systemd/*.path ~/.config/systemd/user/
  systemctl --user daemon-reload
  systemctl --user enable -q astra-core
  systemctl --user restart astra-core
  sleep 2
  systemctl --user enable -q --now astra-backup.timer astra-watchdog.timer astra-builder.path
  curl -fsS localhost:8000/health && echo'
