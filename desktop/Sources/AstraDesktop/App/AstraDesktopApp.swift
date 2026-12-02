import AppKit
import Carbon.HIToolbox
import SwiftUI

@main
struct AstraDesktopApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: delegate.model, delegate: delegate)
        } label: {
            Image(systemName: delegate.model.connection.isConnected ? "circle.dotted.circle" : "circle.dashed")
        }
    }
}

private struct MenuContent: View {
    let model: AppModel
    let delegate: AppDelegate

    var body: some View {
        let connection = model.connection
        Text(connection.isConnected ? "Astra online" + (connection.ownerDevice ? " · owner" : "") : "Astra offline")
        if !connection.isConnected { Button("Reconnect") { connection.reconnectNow() } }
        Divider()
        Button("Talk  (⌥Space)") { model.session.toggleListening() }
        Button("Command Center  (⌥⇧Space)") { delegate.showCommandCenter() }
        Divider()
        Toggle("Speak typed replies", isOn: Binding(get: { model.session.speakReplies },
                                                   set: { model.session.speakReplies = $0 }))
        Toggle("Open at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.launchAtLogin = $0 }))
        Divider()
        Button("Quit Astra") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

/// A borderless panel that floats over everything without taking focus.
private final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model = AppModel()
    private var panel: HUDPanel?
    private var commandCenter: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        Notifier.askPermission()
        model.start()
        makePanel()
        model.session.onPanel = { [weak self] visible in self?.setPanel(visible) }

        // ⌥Space: hold to talk (or tap, then pause). ⌥⇧Space: the Command Center.
        HotKeys.shared.register(id: 1, keyCode: kVK_Space, modifiers: optionKey,
                                down: { [weak self] in self?.model.session.keyDown() },
                                up: { [weak self] in self?.model.session.keyUp() })
        HotKeys.shared.register(id: 2, keyCode: kVK_Space, modifiers: optionKey | shiftKey,
                                down: { [weak self] in self?.toggleCommandCenter() })

        // For development: `Astra --snapshot /path/out.png [--demo]` opens the Command Center,
        // saves a picture of it after a few seconds, and of the talk panel too. With --demo
        // the pictures show made-up sample data instead of the real calendar and to-dos.
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--snapshot"), args.indices.contains(i + 1) {
            let path = args[i + 1]
            let demo = args.contains("--demo")
            showCommandCenter()
            Task {
                try? await Task.sleep(for: .seconds(5))
                if demo { model.connection.loadDemo(); model.session.loadDemo() }
                try? await Task.sleep(for: .seconds(1.5))
                save(commandCenter?.contentView, to: path)
                setPanel(true)
                try? await Task.sleep(for: .seconds(1))
                let renderer = ImageRenderer(content: TalkPanelView(model: model, glass: false).background(HUD.base))
                renderer.scale = 2
                if let image = renderer.cgImage {
                    try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-panel.png")))
                }
                setPanel(false)
                if demo { NSApp.terminate(nil) }
            }
        }
    }

    private func save(_ view: NSView?, to path: String) {
        guard let view, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    // MARK: Talk panel

    private func makePanel() {
        let panel = HUDPanel(contentRect: NSRect(x: 0, y: 0, width: 740, height: 220),
                             styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        let host = NSHostingView(rootView: TalkPanelView(model: model))
        host.sizingOptions = [.preferredContentSize]
        panel.contentView = host
        panel.alphaValue = 0
        self.panel = panel
    }

    private func setPanel(_ visible: Bool) {
        guard let panel else { return }
        if visible {
            let screen = NSScreen.main ?? NSScreen.screens.first
            if let frame = screen?.visibleFrame {
                let size = panel.contentView?.fittingSize ?? panel.frame.size
                panel.setFrame(NSRect(x: frame.midX - size.width / 2, y: frame.maxY - size.height,
                                      width: size.width, height: size.height), display: true)
            }
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.18; panel.animator().alphaValue = 1 }
        } else {
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.35; panel.animator().alphaValue = 0 }) {
                Task { @MainActor in if !self.model.session.panelVisible { panel.orderOut(nil) } }
            }
        }
    }

    // MARK: Command Center

    func toggleCommandCenter() {
        if let window = commandCenter, window.isVisible, window.isKeyWindow {
            window.performClose(nil)
        } else {
            showCommandCenter()
        }
    }

    func showCommandCenter() {
        if commandCenter == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.title = "Astra"
            window.isMovableByWindowBackground = true
            window.backgroundColor = NSColor(red: 0.016, green: 0.027, blue: 0.047, alpha: 1)
            window.appearance = NSAppearance(named: .darkAqua)
            window.minSize = NSSize(width: 1180, height: 760)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentView = NSHostingView(rootView: CommandCenterView(model: model))
            window.setFrameAutosaveName("AstraCommandCenter")
            if !window.setFrameUsingName("AstraCommandCenter") { window.center() }
            commandCenter = window
        }
        NSApp.setActivationPolicy(.regular)
        model.commandCenterOpen = true
        commandCenter?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === commandCenter else { return }
        model.commandCenterOpen = false
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showCommandCenter()
        return false
    }
}
