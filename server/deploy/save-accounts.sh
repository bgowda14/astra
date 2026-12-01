#!/bin/bash
# Saves the Apple Calendar and Gmail logins Astra uses (read-only) into
# ~/astra-data/accounts.env, readable only by you. Run on the laptop:
#   ~/astra/server/deploy/save-accounts.sh
# Press Enter on a question to keep what's already saved.
set -e
FILE="$HOME/astra-data/accounts.env"
umask 077
touch "$FILE"
get() { grep -m1 "^$1=" "$FILE" | cut -d= -f2- || true; }
ask() {  # name, prompt, secret?
  local cur; cur="$(get "$1")"
  local hint=""; [ -n "$cur" ] && hint=" (Enter = keep saved)"
  if [ "$3" = secret ]; then read -s -p "$2$hint: " v; echo; else read -p "$2$hint: " v; fi
  [ -z "$v" ] && v="$cur"
  printf "%s=%s\n" "$1" "$v"
}
{
  echo "# Astra read-only accounts. Written by save-accounts.sh."
  ask APPLE_ID "Apple ID email (for iCloud Calendar)"
  ask APPLE_APP_PASSWORD "Apple app-specific password (xxxx-xxxx-xxxx-xxxx)" secret
  ask GMAIL_ADDRESS "Work Gmail address"
  ask GMAIL_APP_PASSWORD "Gmail app password (16 letters)" secret
} > "$FILE.new"
mv "$FILE.new" "$FILE"
chmod 600 "$FILE"
echo "Saved. Astra picks it up within 5 minutes (or: systemctl --user restart astra-core)."
