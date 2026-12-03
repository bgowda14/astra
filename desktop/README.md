# Astra for Mac

A menu-bar app for talking to Astra from the Mac, plus a full "Command Center" window.

- **Talk** (menu bar): speak, a pause sends. (⌥Space belongs to VORTEX.)
- **⌥⇧Space**: the Command Center (lights, music, TV, camera, today, chat, status).

![Command Center](screenshots/command-center.png)

The talk panel that drops in at the top of the screen when you press ⌥Space:

![Talk panel](screenshots/talk-panel.png)

## Build and install

```bash
./build.sh --open
```

This builds a release, wraps it as `Astra.app`, signs it with your Apple Development
certificate (so the microphone permission sticks between builds) and installs it in
`~/Applications`. It needs macOS 26 or later and Xcode's Swift toolchain.

## Settings

Nothing personal is in this folder. The app reads `~/.astra/brain-url` (the server's
address) and `~/.astra/brain-token` (the owner key), the files `mac/install.sh` writes for
Claude Code. To point it somewhere else:

```bash
defaults write app.astra.desktop AstraServer http://HOST:8000
```

The server treats the Mac as the owner only if the key matches, the Mac's address is in
`ASTRA_PERSONAL_DEVICES`, and it connects over the home network or Tailscale.

## Layout

- `Core/`: the link to the server, voice, the talk session, shortcuts, notifications.
  `Lights.swift` and `LocalRules.swift` are copies of the iPhone app's files; keep them in step.
- `Design/`: the HUD look (colours, cards, the animated core).
- `Views/`: the talk panel and the Command Center.

`Astra --snapshot /tmp/cc.png` saves pictures of the window and talk panel (for checking the design);
add `--demo` to fill them with made-up sample data instead of your real calendar. The pictures
in `screenshots/` were made that way.
