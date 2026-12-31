# ASTRA Health

A personal food diary for iPhone. Snap a meal, and Claude estimates its calories, protein, carbs and fat.
A dashboard shows protein, carbs, fat and calories against your goals, by day and by week.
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
5. In the app, tap the gear and paste your Anthropic API key. It is kept in the iOS Keychain.

## How it is put together

- `Core/ClaudeClient.swift` sends the photo to the Anthropic API and reads the answer; `Core/Estimate.swift` holds the
  prompt and the JSON shape; `Core/MealReview.swift` runs one photo from estimate to result.
- `Core/Models.swift` has what is stored: diary entries, My Foods and the daily goals. Photos are not stored.
- `Core/Sync.swift` keeps the phone and Astra the same: `context.commit()` saves and marks a change, and `Syncer` sends
  it and fetches Astra's. The server's side is `server/astra_core/food.py`. The later change to a record wins.
- `Pages/` has one file per screen, `Design/` has Astra's look.
- In debug builds, `CLAUDE_BASE_URL` in the environment points the app at a stand-in server for testing, and
  `ASTRA_HEALTH_SERVER` does the same for Astra. The simulator never uses the real Astra by itself.
