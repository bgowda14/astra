# ASTRA Health

A personal food diary for iPhone. Snap a meal, and AI estimates its calories, protein, carbs and fat.
If it got something wrong, say or type what to change and it estimates again.
Or tap the microphone and tell Astra what you had, what to change or what to delete. The Diary page has one
card each for breakfast, lunch, dinner and snacks that opens to show its foods, and rings with
how much of each goal you have reached. A dashboard shows protein, carbs, fat and calories against your goals, by day and by week.
SwiftUI, Swift 6, iOS 17 or later, SwiftData on the phone, and an optional copy on your Astra server, so you can log,
change and delete food or set goals by telling Astra.

## Put it on your iPhone

1. Open `AstraHealth.xcodeproj` in Xcode.
2. Click the blue project icon, choose the **AstraHealth** target, open **Signing & Capabilities** and pick your
   **Team**. (Or copy `Local.xcconfig.example` to `Local.xcconfig` and put your team ID and bundle prefix there; that
   file isn't in git.)
3. Connect and unlock the iPhone, choose it at the top of the window, and press **Run** (Cmd+R).
   If iOS asks, turn on Settings > Privacy & Security > Developer Mode.
4. To connect it to Astra, set `HEALTH_SERVER_HOST` in `Local.xcconfig` to the server's Tailscale name, and list the
   iPhone's Tailscale address in `ASTRA_PERSONAL_DEVICES` in the server's `.env`. Left empty, the diary stays on the
   phone.
5. Connected to Astra, photo estimates work right away with Astra's own OpenAI key, which stays on the server. To use
   Claude instead, or without Astra, tap the gear and paste an Anthropic API key. It is kept in the iOS Keychain.

## How it is put together

- `Core/AstraClient.swift` sends the photo to Astra, and `Core/ClaudeClient.swift` sends it to the Anthropic API when
  the app has its own key; `Core/Estimate.swift` holds the
  prompt and the JSON shape; `Core/MealReview.swift` runs one photo from estimate to result.
- `Core/Listener.swift` turns speech into text, `Core/Talk.swift` holds the conversation with Astra and
  `Pages/TalkPage.swift` shows it. `Design/SpeakField.swift` is the microphone field, also used to correct a photo. Astra's side is `/me/food/say` in `server/astra_core/main.py`.
- `Core/Models.swift` has what is stored: diary entries, My Foods and the daily goals. Photos are not stored.
- `Core/Sync.swift` keeps the phone and Astra the same: `context.commit()` saves and marks a change, and `Syncer` sends
  it and fetches Astra's. The server's side is `server/astra_core/food.py`. The later change to a record wins.
- `Pages/` has one file per screen, `Design/` has Astra's look.
- In debug builds, `CLAUDE_BASE_URL` in the environment points the app at a stand-in server for testing, and
  `ASTRA_HEALTH_SERVER` does the same for Astra. `ASTRA_HEALTH_SPEECH` plays a sound file into the
  microphone button. The simulator never uses the real Astra by itself.
