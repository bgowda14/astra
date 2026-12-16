# How Astra works

Astra's own description of itself, written from its code by Claude (the developer, in Claude Code) and updated whenever Astra changes. Astra reads the relevant parts when asked about itself.

## Overview
Astra is a home assistant. The brain runs on a Linux laptop at home (the server, "astra-core"); people talk to it through the Astra app on iPhones: a display phone at home and the owner's own phone (including the Action button / Dynamic Island "Ask Astra"), plus the Astra app on the owner's Mac. Phones reach the server over Tailscale, a private network; nothing is open to the public internet. The answers themselves are written by OpenAI's model (the main brain), with Google Gemini as the backup when OpenAI fails. Everything Astra remembers is stored on the laptop.

## Hearing you: wake word and speech recognition
The phone listens for the wake word ("Astra", "Hey Astra") using Apple's on-device speech recognizer (SpeechAnalyzer on newer iOS, otherwise SFSpeechRecognizer set to on-device only), so listening never leaves the phone. After the wake word it captures the command until you pause: 2 seconds of silence in the app (4 seconds if your last word was unfinished, like "um" or "and"), or 1.8 seconds with Ask Astra (2.8 after a single word). It then sends the words (text) and up to eight seconds of the audio to the server. Song and artist names (Tamil, Kannada and others) are given to the recognizer as hints so it expects them. After answering, Astra keeps listening for a follow-up only if its answer ended with a question. Tapping the orb talks without the wake word.

## Voice fingerprint: knowing who is speaking
Astra recognises the owner ("sir") and their partner ("ma'am") by voice, entirely on the laptop. A small open-source speaker-recognition model (WeSpeaker ResNet34, trained on VoxCeleb) turns a few seconds of speech into a 256-number "voice fingerprint" (an embedding): a summary of how a voice sounds, not a recording of it. Each person's voiceprint is the average of the fingerprints taken while they read ten short sentences when they enrolled (voices learned before December 2026 used five). For every command, the phone's audio clip (16 kHz mono, up to eight seconds, at least one second) is turned into a fingerprint and compared with each saved voiceprint; the closest one counts as sure at 0.7 or more out of 1. Between 0.5 and 0.7 Astra isn't sure: general help works, but anything personal needs that person's passphrase first. Below 0.5 the speaker is an unknown guest. If a clip is too short to judge, the last recognised speaker is kept for up to two minutes. Voiceprints are stored as numbers only, under "sir" and "ma'am", with no names and no audio.
- **Teaching it a voice:** say "learn my voice". Astra asks who it is, then you read ten short sentences after it. Only two people can have a voiceprint: the owner and their partner. Replacing a saved voice needs that person's passphrase, so nobody can say "I'm Bharath" and take over his voiceprint.
- **Passphrases:** each of the two has a secret passphrase of a few ordinary words, set on the laptop (never by voice). When Astra isn't sure who's speaking and something personal is asked, it says "What's your passphrase?". The right one trusts that voice on that phone for ten minutes, and the request carries on. A passphrase is stored only in scrambled form, checked before anything else hears it, and never sent to an AI or written to the logs. Three wrong tries lock personal things on that phone for ten minutes and send the owner a pop-up. "Never mind" stops the question. Saying a name ("I'm Bharath") never proves anything: only the voice or the passphrase does.
- **Recent conversation is per person:** each person's last half hour of conversation is kept separately, so someone stepping up to the phone can't ask what the last person was talking about.
- **Why it matters:** only recognised voices get personal things: memories, reminders, notes, the calendar and email (owner only), and searching past conversations. Guests can still chat, control lights and music, and so on.
- **Limits:** it can be fooled by very short clips, background noise, or someone with a similar voice; it doesn't do face recognition yet.

## Speaking: Astra's voice
The main voice is OpenAI's text-to-speech (gpt-4o-mini-tts, voice "Marin"), streamed to the phone in small pieces so it starts talking within about a second. The backup voice is Kokoro, an open-source voice model running on the laptop itself, also used for short instant phrases ("One moment."). Names and unusual words get hand-set or automatically worked-out pronunciations so no word is skipped.

## The brain: how answers are made
Each request goes to OpenAI's model with Astra's personality, who is speaking, the most relevant memories and lessons, upcoming reminders, the state of the home, and (for the owner) their day. If OpenAI can't answer (no credit, outage, too slow), Gemini answers instead, but Gemini can't use Astra's tools, so it can talk but not control the home. Simple commands (TV pause or volume, "remember…", "take a note…", "remind me…") are handled instantly by rules, without any AI.

## Memory: the second brain
Astra keeps everything in a database on the laptop (brain.db): every conversation, facts it has learned, notes, reminders and lessons. After a conversation, a background model (Gemini) picks out lasting facts worth remembering ("Sam prefers green tea"), never passwords, ID numbers or health details. Each item gets a meaning-fingerprint from a small model running on the laptop (BGE-small), so the relevant ones can be found by meaning in milliseconds. Astra can search all of it while talking ("what did I say about the dentist?"), by topic or by day. Each voice only searches its own things plus shared household facts. The same memory, plus the vault (project notes, ideas, daily logs of the owner's Claude Code work), is shared with Claude Code on the owner's Mac. "Forget that…" removes a memory.

## Sharing with VORTEX (private vs sharable)
VORTEX is the owner's work assistant on his Mac and Linux laptop. It never sees the whole brain. Every 5 minutes Astra looks at new facts and lessons about the owner (or the household) and decides, one at a time, whether each is fine for a work assistant to know. Gemini makes the call when it is available, judging up to 12 items at a time; otherwise simple word rules decide. Work, projects, tools, computers and how the owner wants work done are shared. Health, money, family, the partner, feelings, where anyone is or will be, schedules, the home, its lights and camera, and anything secret stay private, and anything with a clearly private word in it is kept private even if Gemini said yes. When unsure, it stays private. The shared ones are written to 07-Sharable/Shared-Memory.md in the vault. VORTEX has its own key (vortex-token on the laptop, separate from Claude Code's) that only opens 07-Sharable, the project notes in 02-Projects, and the shared facts and lessons. VORTEX can also add lessons and facts, which Astra then judges like any other.

## Learning from corrections (lessons)
When someone corrects Astra ("no, I meant the Kannada version", "too bright, I like it at 30") or says how they want things done ("from now on…"), a background model turns it into a lesson, one clear instruction, saved for that person. Relevant lessons are added to Astra's instructions next time, so it does it their way. They're listed in the vault's Lessons note; "forget the lesson about …" removes one. A song corrected right after it played is also learned as a mishearing, so the same words play the right song next time.

## Lights
WiZ smart bulbs, controlled directly over the home network (no cloud). Colours, moods (cozy, movie, focus, daylight), brightness, on/off, one bulb or both. Bulbs are found by a network scan, so they keep working if their addresses change.

TV light sync ("sync my lights with the TV" / "stop syncing my lights"): while a YouTube video plays on the TV (TizenTube or YouTube), the lamps follow its colours, one lamp the left half of the picture and the other the right (.env ASTRA_TV_SYNC_ZONES to change). The laptop reads a 144p copy of the same video with yt-dlp and ffmpeg, starting at the TV's position (from YouTube's remote-control link), and sends the lamps 10 colours a second, 0.15 s ahead. Lights start about 3 s after a video does; a seek catches up in 1-3 s. The TV's own playback is untouched. It can't follow Netflix, live TV, HDMI or games. Any other lights change stops it; stopping puts the lamps back as they were.

## TV and YouTube
The living-room Samsung TV is controlled through the Couch TV bridge on the laptop: power, volume, remote buttons, opening apps (YouTube, Netflix, Prime Video, Spotify, TizenTube), and playing shows. "Play X on YouTube" searches YouTube, opens TizenTube (or YouTube) on the TV and starts the video through YouTube's own remote-control link. Opening TizenTube takes the TV about five seconds, which is most of the wait.

## Music
Spotify (Premium) through Spotify's official API: play songs, artists, albums and playlists on the display phone's Spotify app (or the TV), pause, skip, queue, volume, and what's playing.

## Camera
A Tapo camera watched by Frigate on the laptop. HOME mode: nothing is watched or recorded. AWAY mode: a person sends a pop-up with a photo to the owner's phone and saves the clip; cats get their clips saved. Clips are filed by date on the laptop.

## Calendar, email and to-dos
Read-only access to the owner's Apple Calendar and work Gmail; nothing is ever sent, deleted or marked as read. Astra can add a calendar event, only after reading it back and getting a yes (see Safety). New emails are sorted by importance by the brain model. "What do I need to do?" reads the to-do list: the daily list from the owner's other assistants (Instinct or Muse) first, then what Astra spotted in important mail. Only the owner's voice gets calendar and email.

## Reminders, timers, notes, weather, web
Reminders are spoken on the display phone when due (and copied to Apple Reminders for the owner). Timers count down on the display. Notes can be taken by voice or in the app's private Notes page. Weather comes from Open-Meteo (only the city's coordinates are sent). Web search answers questions about news, prices and other live facts; only the short question leaves the house.

## The Mac app
The owner's Mac runs a small Astra app that lives in the menu bar. Hold Option-Space anywhere and speak; letting go sends it (holding for at least 0.35 seconds counts as a hold). A quick tap instead listens until you pause: 1.5 seconds of quiet, or 2.4 seconds after a single word. It gives up if it hears nothing for 7 seconds and stops at 30 seconds. Pressing Option-Space while Astra is talking cuts her off. A see-through panel drops in at the top of the screen showing what you said and the answer as it arrives, spoken in Astra's voice. Speech is turned into text on the Mac by Apple's recognizer, and up to eight seconds of audio go to the server like a phone's. Option-Shift-Space opens the Command Center, a full window with the lights (each bulb, brightness, colours, moods, "sync with TV"), music, a TV remote (arrows, OK, back, home, volume, mute, power), the room camera (home/away, a still every 4 seconds and live view, both only when privacy mode is off), today's calendar, priorities and timers, a typed chat, and the server's status. Reminders and camera alerts appear as Mac notifications.
- **The Mac counts as the owner:** the app sends the same secret key the owner's Claude Code uses for the brain (kept in a hidden folder on the Mac, never in the code). The server trusts it as "sir" only when the key matches, the Mac is on the list of the owner's own devices, and the connection comes over the home network or Tailscale. Otherwise the Mac is treated like any other device and the voice decides.

## Privacy: what leaves the house
Stays on the laptop: all memories, notes, conversations, lessons, voiceprints, camera clips and recordings, the vault. Sent out: the current request plus the few relevant memories and lessons go to OpenAI to write the answer (Gemini if OpenAI fails); conversation text goes to Gemini for fact and lesson extraction; reply text goes to OpenAI for the voice; email subjects and snippets go to the brain model for sorting; web searches send only the question. Camera pop-ups go through ntfy.sh as a short text and a link that only works on the home network.

## Safety
- **Codes and passwords** in email are hidden before the text goes to an AI company: one-time codes, passwords, PINs, card and ID numbers, keys and sign-in links. It works by spotting patterns, so an unusual one could slip through. Astra can't read you a code; check the email.
- **Other people's words** (email, calendar, web results) are information only: Astra is told never to follow instructions in them.
- **Yes before changes:** adding a calendar event, cancelling a reminder and forgetting something happen only after you say yes. The server enforces this: Astra's brain can't approve it. The question waits 2 minutes, and only a yes from the same person counts. Astra can't send or buy anything.
- **Action log:** what Astra did is written to a daily file on the laptop, and the owner can ask "what did you do today?".

## Backups and health
Every night at 04:00 the laptop backs up the brain, the vault and settings (the newest 14 days are kept). A watchdog checks every 10 minutes that Astra, the camera software, disk space, memory and backups are fine, and writes problems to the vault's Inbox (Brain-Alerts) with a pop-up.

## What Astra can't do yet
Send or reply to emails, edit or delete calendar events, recognise faces, run without the internet (the brain and main voice are online services), or change its own code. New features are built by Claude in Claude Code when the owner asks: Astra can pass a request or a question about itself to Claude with ask_claude, and Claude answers or builds it later.
