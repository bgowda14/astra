# Astra

A home AI assistant that runs on a small Linux server and is spoken to through an iPhone or a Mac.

Say "Hey Astra" to a phone on a charger, or press the Action button, and ask it to run the lights,
play something on the TV, set a reminder or tell you what your day looks like.

> An early, personal prototype, built for one home. Expect to adapt it before it works in yours.

## What it does

| Area | Features |
|---|---|
| Voice | On-device speech recognition with a wake phrase, spoken replies, follow-up questions, speaker recognition for two enrolled voices |
| Memory | Learns lasting facts, notes and reminders, private search over notes and past conversations |
| iPhone | Always-on landscape display, Dynamic Island and Action button assistant, Siri shortcuts |
| Mac | Menu-bar app: hold ⌥Space to talk from any app, and a full-screen Command Center for the whole house ([more](desktop/README.md)) |
| Home | Smart lights (color, brightness, moods, double clap), TV control and YouTube playback |
| Camera | Home and Away modes, person alerts with a snapshot. Video clip saving is implemented but not yet reliable |
| Your day | Apple Calendar (read, and add events after confirmation), read-only email sorting, to-do list, timers, web search |

## On the Mac

![The Astra Command Center on macOS](desktop/screenshots/command-center.png)

## How it fits together

```
 iPhone app (SwiftUI)  ── WebSocket over Tailscale ──▶  astra-core (Python, FastAPI)
   speech to text on the phone                            language models and tools
   orb, pages, Live Activity                              SQLite memory + local embeddings
                                                          lights · TV · calendar · email
 Tapo camera ──▶ Frigate (person and cat detection) ──MQTT──▶ alerts through ntfy
```

## Tech stack

- **macOS:** SwiftUI, Swift Package Manager, Carbon global hot keys, Speech, AVFoundation
- **iOS:** Swift 6, SwiftUI, Speech, AVFoundation, App Intents, ActivityKit, WidgetKit
- **Server:** Python, FastAPI, WebSockets, systemd, pytest
- **Data:** SQLite, a Markdown notes vault, BGE-small embeddings (FastEmbed) with NumPy search
- **Models:** OpenAI for reasoning, tool calling and speech; Google Gemini as backup and for memory
  extraction; on the server, WeSpeaker for speaker recognition and Kokoro as the backup voice
- **Camera:** Frigate with MobileNet v2 on OpenVINO, Mosquitto, ntfy, Docker Compose

## What leaves the house

Memory and recordings are stored on the home server. Conversations go to the language model
providers (OpenAI, Google), email text goes to OpenAI for sorting, and web searches and video
searches go to those services. Speech is turned into text on the phone.

## Setting it up

1. **Server** (Linux with [uv](https://docs.astral.sh/uv/)): copy `server/.env.example` to `.env` on
   the server and add your keys, then run `server/deploy/deploy.sh you@your-server`.
2. **App** (Xcode, iOS 26 or later): copy `ios/AstraDisplay/Local.xcconfig.example` to
   `Local.xcconfig`, fill in your team, bundle prefix and server, then build.
3. **Mac app** (optional, macOS 26 or later): `desktop/build.sh --open`. See [desktop/README.md](desktop/README.md).
4. **Camera** (optional): see the scripts in `server/deploy/`.

Server tests (293 pass locally, also run in CI on every change to `server/`):

```bash
cd server && uv run pytest
```

The Swift apps have no automated tests yet.

## How it was built

Designed and directed by me, and written with the help of an AI coding assistant (Claude Code).
