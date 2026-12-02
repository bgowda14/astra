#!/usr/bin/env bash
# Run ON THE LAPTOP (in its own terminal, not over a shared screen):
#   ~/astra/server/deploy/set-passphrase.sh sir      (Bharath)
#   ~/astra/server/deploy/set-passphrase.sh ma'am    (Pooja)
# Typed into a hidden prompt; only a scrambled form is stored.
set -euo pipefail
cd "$(dirname "$0")/.."
exec ~/.local/bin/uv run --no-dev python -m astra_core.voiceauth set "${1:?say sir or ma\'am}"
