# ASTRA Health

A personal food diary for iPhone. Snap a meal, and Claude estimates its calories, protein, carbs and fat.
SwiftUI, Swift 6, iOS 17 or later, SwiftData on the phone, no server.

## Put it on your iPhone

1. Open `AstraHealth.xcodeproj` in Xcode.
2. Click the blue project icon, choose the **AstraHealth** target, open **Signing & Capabilities** and pick your
   **Team**. (Or copy `Local.xcconfig.example` to `Local.xcconfig` and put your team ID and bundle prefix there; that
   file isn't in git.)
3. Connect and unlock the iPhone, choose it at the top of the window, and press **Run** (Cmd+R).
   If iOS asks, turn on Settings > Privacy & Security > Developer Mode.
4. In the app, tap the gear and paste your Anthropic API key. It is kept in the iOS Keychain.

## How it is put together

- `Core/ClaudeClient.swift` sends the photo to the Anthropic API and reads the answer; `Core/Estimate.swift` holds the
  prompt and the JSON shape; `Core/MealReview.swift` runs one photo from estimate to result.
- `Core/Models.swift` has the two stored things: diary entries and My Foods. Photos are not stored.
- `Pages/` has one file per screen, `Design/` has Astra's look.
- In debug builds, `CLAUDE_BASE_URL` in the environment points the app at a stand-in server for testing.
