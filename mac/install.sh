#!/usr/bin/env bash
# Sets up the nightly second-brain sync on this Mac (no sudo):
#   mac/install.sh user@laptop        (fetches the brain key once over SSH)
set -euo pipefail
cd "$(dirname "$0")"
HOST="${1:?give user@host of the Astra laptop}"
mkdir -p ~/.astra && chmod 700 ~/.astra
(umask 077; ssh "$HOST" 'cat ~/astra-data/mcp-token' > ~/.astra/brain-token)
echo "http://${HOST#*@}:8000/mcp" > ~/.astra/brain-url
AGENT=~/Library/LaunchAgents/com.astra.brain-sync.plist
sed -e "s#__SCRIPT__#$PWD/brain_sync.py#" -e "s#__LOG__#$HOME/.astra/brain-sync.log#" com.astra.brain-sync.plist > "$AGENT"
launchctl bootout "gui/$(id -u)" "$AGENT" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$AGENT"
echo "Installed: the brain syncs every day at 04:00 (log: ~/.astra/brain-sync.log)."
