# Mac side of Astra's second brain

`brain_sync.py` runs every night at 04:00 (launchd) and writes into the vault on the laptop
(Astra Brain, on the shared drive) through Astra's memory connection:

- `04-Claude-Code/YYYY/YYYY-MM/YYYY-MM-DD.md`: each day's Claude Code sessions by project (your
  requests and Claude's answers; no tool output; keys and passwords blanked)
- `04-Claude-Code/Memory/`: Claude Code's own memory notes
- `02-Projects/`: one note per project on this Mac, with a block of facts kept up to date; the rest
  of each note is yours and is never touched

Set up once: `mac/install.sh user@laptop`. Run by hand: `python3 mac/brain_sync.py` (add
`--dry-run` to only show what it would write). Remove: `launchctl bootout gui/$(id -u)
~/Library/LaunchAgents/com.astra.brain-sync.plist` and delete that file.

Claude Code itself is connected with `claude mcp add --transport http --scope user astra
http://<laptop>:8000/mcp --header "Authorization: Bearer <key>"` (the key is
`~/astra-data/mcp-token` on the laptop).
