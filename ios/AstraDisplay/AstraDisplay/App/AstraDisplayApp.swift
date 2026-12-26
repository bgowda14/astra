import SwiftUI

@main
struct AstraDisplayApp: App {
    @State private var appState = AppState()
    @State private var connection = ConnectionManager()
    @State private var lights = LightsStore()
    @State private var voice = VoiceEngine()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(appState)
                .environment(connection)
                .environment(lights)
                .environment(voice)
                .preferredColorScheme(appState.isNight ? .dark : .light)
                .tint(Theme.rose)
                .statusBarHidden()
                .persistentSystemOverlays(.hidden)
                .onAppear {
                    // Astra lives on the charger 24/7 — never let the screen sleep.
                    UIApplication.shared.isIdleTimerDisabled = true
                    AstraShortcuts.updateAppShortcutParameters()   // tells Siri about "lights on / off"
                    IslandSession.shared.appVoice = voice
                    connection.connect()
                    let brain = Brain(lights: lights, connection: connection)
                    voice.handler = { command, clip in brain.respond(to: command, voice: clip) }
                    connection.onReminder = { text, wav in voice.announce(text, wav: wav) }
                    lights.send = { macs, on, hue, sat, bright in
                        connection.setLights(macs, on: on, hue: hue, saturation: sat, brightness: bright)
                    }
                    lights.sendSync = { macs, on in connection.syncLights(macs, on: on) }
                    connection.onLightsState = { bulbs, sync in lights.update(fromServer: bulbs, sync: sync) }
                    // Claps only turn the lights ON (a stray noise must never plunge
                    // the room into darkness); "Astra, lights off" turns them off.
                    voice.claps.onTripleClap = { if !lights.anyOn { lights.setAll(true) } }
                    voice.claps.onMeasure = { b, clap in
                        connection.sendClapMeasure(peak: b.peak, rms: b.rms, duration: b.duration, crest: b.crest, clap: clap)
                    }
                }
                .task { await voice.start() }
                // The Action button asked Astra to listen: wait until the app is in front.
                .task(id: ShortcutRequests.shared.talk && scenePhase == .active) {
                    guard ShortcutRequests.shared.talk, scenePhase == .active else { return }
                    try? await Task.sleep(for: .milliseconds(500))
                    guard !Task.isCancelled else { return }
                    voice.listenNow()
                    ShortcutRequests.shared.talk = false
                }
                .onChange(of: scenePhase) {
                    // Your own phone sleeps and wakes; reconnect right away.
                    // The app may run in the background for the Island, so give up
                    // the mic on leaving: "Hey Astra" listens only while Astra is open.
                    if scenePhase == .background { voice.suspend() }
                    if scenePhase == .active {
                        voice.resume()
                        connection.reconnectNow()
                        Task { await PrivateNotes.shared.flush() }
                    }
                }
                // Back in touch with home: send any notes that were waiting.
                .onChange(of: connection.status) {
                    if connection.status == .connected { Task { await PrivateNotes.shared.flush() } }
                }
        }
    }
}
