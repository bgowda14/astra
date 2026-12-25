import os
from pathlib import Path

HOST = os.getenv("ASTRA_HOST", "0.0.0.0")
PORT = int(os.getenv("ASTRA_PORT", "8000"))
DATA_DIR = Path(os.getenv("ASTRA_DATA_DIR", "~/astra-data")).expanduser()
# The household. Real names and notes live only in the server's .env.
OWNER_NAME = os.getenv("ASTRA_OWNER_NAME", "").strip() or "Alex"       # addressed as "sir"
PARTNER_NAME = os.getenv("ASTRA_PARTNER_NAME", "").strip() or "Sam"    # addressed as "ma'am"
# Other spellings the speech recognizer writes for the owner's name, comma-separated.
OWNER_ALIASES = [a.strip().lower() for a in os.getenv("ASTRA_OWNER_ALIASES", "").split(",") if a.strip()]
# Something about the owner that matters for their email and calendar, e.g.
# "planning a house move, so those emails matter most". Optional.
OWNER_NOTE = os.getenv("ASTRA_OWNER_NOTE", "").strip()

# Email sorting: the kind of mail that matters most to you right now (all
# optional). A short name, what belongs in it, what to treat as noise, and
# words that mark it when there's no AI to sort with.
MAIL_FOCUS = os.getenv("ASTRA_MAIL_FOCUS", "").strip().lower()        # e.g. "house move"
MAIL_FOCUS_ABOUT = os.getenv("ASTRA_MAIL_FOCUS_ABOUT", "").strip()
MAIL_FOCUS_SKIP = os.getenv("ASTRA_MAIL_FOCUS_SKIP", "").strip()
MAIL_FOCUS_WORDS = [w.strip().lower() for w in os.getenv(
    "ASTRA_MAIL_FOCUS_WORDS", "urgent,deadline,action required").split(",") if w.strip()]

# Camera recordings. On the SSD for now; moves to the HDD's Entertainment
# partition (/mnt/entertainment/Astra/Recordings) once Windows Fast Startup
# is off and it mounts read-write.
RECORDINGS_DIR = Path(os.getenv("ASTRA_RECORDINGS_DIR", "~/astra-data/Recordings")).expanduser()
# The SSD is small: oldest clips are deleted past this size (until the HDD move).
RECORDINGS_CAP_GB = float(os.getenv("ASTRA_RECORDINGS_CAP_GB", "40"))

# Private notes and search (/me/...): only these Tailscale addresses, which should
# be your own phone and computer. Empty: only this laptop itself.
PERSONAL_DEVICES = {a.strip() for a in os.getenv("ASTRA_PERSONAL_DEVICES", "").split(",") if a.strip()}

# The shared drive: a folder on the laptop that the iPhone (Files app) and the
# Mac (Finder) open over Tailscale, like Dropbox (deploy/setup-shared-drive.sh).
SHARED_DIR = Path(os.getenv("ASTRA_SHARED_DIR", "~/AstraDrive")).expanduser()
CAT_RECORDINGS_DIR = SHARED_DIR / "Cat Recordings"
CAT_RECORDINGS_CAP_GB = float(os.getenv("ASTRA_CAT_RECORDINGS_CAP_GB", "30"))

# Second-brain backups (astra_core/backup.py, daily at 04:00): one file a day in
# each folder, newest BACKUP_KEEP kept. The SSD copy, plus the hard disk's
# Entertainment partition (skipped while Windows keeps it read-only).
BACKUP_DIRS = [Path(p.strip()).expanduser() for p in os.getenv(
    "ASTRA_BACKUP_DIRS", "~/astra-data/backups,/mnt/entertainment/Astra/Backups").split(",") if p.strip()]
BACKUP_KEEP = int(os.getenv("ASTRA_BACKUP_KEEP", "14"))
# The second brain's vault: one folder of Markdown on the shared drive, opened
# on the Mac in Obsidian. You write in Projects, Ideas and Inbox; Astra writes
# its own part (conversations, memories, lessons) in 05-Astra.
VAULT_DIR = Path(os.getenv("ASTRA_VAULT_DIR", str(SHARED_DIR / "Astra Brain"))).expanduser()
# Claude Code (and other agents) reach the brain at /mcp with this key, kept in
# ~/astra-data/mcp-token (made on first start). Empty file = /mcp switched off.
MCP_TOKEN_FILE = DATA_DIR / "mcp-token"
# VORTEX (the owner's work assistant) gets its own, smaller key: only the Sharable
# folder, the projects and the memories Astra decided to share (see share.py).
VORTEX_TOKEN_FILE = DATA_DIR / "vortex-token"

# Camera (M7): Frigate + Mosquitto + ntfy on this laptop (server/deploy/camera).
CAMERA_NAME = os.getenv("ASTRA_CAMERA_NAME", "room")
CAMERA_HOST = os.getenv("ASTRA_CAMERA_HOST", "")   # the Tapo C200's address on your network
CAMERA_NET_HELPER = os.getenv("ASTRA_CAMERA_NET_HELPER", "/usr/local/sbin/astra-camera-net")
FRIGATE_URL = os.getenv("ASTRA_FRIGATE_URL", "http://127.0.0.1:5000")
GO2RTC_URL = os.getenv("ASTRA_GO2RTC_URL", "http://127.0.0.1:1984")
MQTT_HOST = os.getenv("ASTRA_MQTT_HOST", "127.0.0.1")
MQTT_PORT = int(os.getenv("ASTRA_MQTT_PORT", "1883"))
NTFY_URL = os.getenv("ASTRA_NTFY_URL", "http://127.0.0.1:8090")
NTFY_TOPIC = os.getenv("ASTRA_NTFY_TOPIC", "")   # empty: a random one in ~/astra-data/ntfy-topic.txt
# The pop-up goes through ntfy.sh on this private channel (text + a link to
# the photo on the laptop). Empty: no pop-ups, only the laptop's own ntfy.
NTFY_PUBLIC_URL = os.getenv("ASTRA_NTFY_PUBLIC_URL", "https://ntfy.sh")
NTFY_PUBLIC_TOPIC = os.getenv("ASTRA_NTFY_PUBLIC_TOPIC", "")

# Weather (Open-Meteo, no key): only these coordinates are sent.
WEATHER_LAT = float(os.getenv("ASTRA_WEATHER_LAT", "40.7128"))
WEATHER_LON = float(os.getenv("ASTRA_WEATHER_LON", "-74.0060"))
WEATHER_PLACE = os.getenv("ASTRA_WEATHER_PLACE", "New York")
WEATHER_ENABLED = os.getenv("ASTRA_WEATHER", "1") == "1"

# Senders whose "to-do" emails are your daily priority list (lower-case parts
# of the name or address). Their list comes first; Astra's own screening after.
TODO_SENDERS = [x.strip().lower() for x in os.getenv("ASTRA_TODO_SENDERS", "instinct,muse").split(",") if x.strip()]
# The brain. The key lives only in the server's .env (never in git or the app).
GEMINI_API_KEY = os.getenv("GEMINI_API_KEY", "")
GEMINI_MODEL = os.getenv("GEMINI_MODEL", "gemini-3.5-flash-lite")
# Tried in order when the main model is overloaded, retired or slow.
GEMINI_FALLBACKS = [m.strip() for m in os.getenv(
    "GEMINI_FALLBACKS", "gemini-3.5-flash,gemini-3.8-flash").split(",") if m.strip()]

# Main brain: OpenAI (paid credit) when a key and model are set; Gemini (free)
# is then the automatic backup and still does the background memory work.
OPENAI_API_KEY = os.getenv("OPENAI_API_KEY", "")
OPENAI_MODEL = os.getenv("OPENAI_MODEL", "")
WEB_SEARCH_MODEL = os.getenv("ASTRA_WEB_SEARCH_MODEL", "")   # empty: the main brain model
# Main voice: OpenAI text-to-speech ("Marin", picked 2026-11-16). Empty voice =
# use the local Kokoro voice only.
# A better second listen to each request (hearing.py), e.g. gpt-transcribe. Empty: off, recordings stay home.
HEARING_MODEL = os.getenv("ASTRA_HEARING_MODEL", "")
OPENAI_TTS_MODEL = os.getenv("OPENAI_TTS_MODEL", "gpt-4o-mini-tts")
OPENAI_TTS_VOICE = os.getenv("OPENAI_TTS_VOICE", "marin")
OPENAI_TTS_INSTRUCTIONS = os.getenv("OPENAI_TTS_INSTRUCTIONS", (
    "Speak like a warm, playful friend chatting in their living room: natural and relaxed, with real "
    "expression. Let your voice smile when something's fun, sound genuinely curious when you ask a "
    "question, and soften when the news is bad. Vary your pace and intonation like a real person. "
    "Never sound like an announcer or an assistant reading a script."))

# Astra's voice: Kokoro neural TTS on this machine's CPU. Speaker 3 = "Heart"
# (warm American female), chosen 2026-11-16.
MODELS_DIR = DATA_DIR / "models"
TTS_MODEL_DIR = Path(os.getenv("ASTRA_TTS_MODEL_DIR", str(MODELS_DIR / "kokoro-multi-lang-v1_0"))).expanduser()
TTS_VOICE = int(os.getenv("ASTRA_TTS_VOICE", "3"))
TTS_THREADS = int(os.getenv("ASTRA_TTS_THREADS", "4"))  # fastest on the i5-8250U (measured)
TTS_SPEED = float(os.getenv("ASTRA_TTS_SPEED", "1.08"))  # a touch quicker sounds livelier

# Who's speaking: voiceprints compared with a speaker-embedding model.
SPEAKER_MODEL = Path(os.getenv("ASTRA_SPEAKER_MODEL", str(MODELS_DIR / "wespeaker_en_voxceleb_resnet34_LM.onnx"))).expanduser()
SPEAKER_THRESHOLD = float(os.getenv("ASTRA_SPEAKER_THRESHOLD", "0.5"))
# At or above this, a voice is sure enough for personal things (memories, email,
# calendar, notes). Between the two, Astra asks for that person's passphrase first.
SPEAKER_STRONG = float(os.getenv("ASTRA_SPEAKER_STRONG", "0.7"))
VOICES_DIR = DATA_DIR / "voices"

# Address people as "sir"/"ma'am"? Off since 2026-11-16 at the user's request
# (it felt forced); set ASTRA_USE_TITLES=1 in .env to bring titles back.
USE_TITLES = os.getenv("ASTRA_USE_TITLES", "0") == "1"

VERSION = "0.13.0"
