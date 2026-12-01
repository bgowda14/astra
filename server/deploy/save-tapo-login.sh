#!/bin/bash
# Saves your Tapo app login password so Astra can switch the camera's privacy
# mode (Tapo only allows that with the app login, not the camera account).
# Run on the LAPTOP (your user on the server):  ~/astra/server/deploy/save-tapo-login.sh
set -e
FILE="$HOME/astra-data/camera.env"
[ -f "$FILE" ] || { echo "Missing $FILE (the camera account). Run save-camera-account first." >&2; exit 1; }
read -s -p "Tapo app password (the one you sign in to the Tapo app with): " p; echo
umask 077
grep -v "^TAPO_CLOUD_PASSWORD=" "$FILE" > "$FILE.new" || true
printf "TAPO_CLOUD_PASSWORD=%s\n" "$p" >> "$FILE.new"
mv "$FILE.new" "$FILE"; chmod 600 "$FILE"
echo "Saved. Astra uses it within a minute (or: systemctl --user restart astra-core)."
