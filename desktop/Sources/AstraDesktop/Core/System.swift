import AppKit
import Carbon.HIToolbox
import ServiceManagement
import UserNotifications

/// Global shortcuts that work in any app (Carbon hot keys: they report both
/// press and release, and need no Accessibility or Input Monitoring permission).
@MainActor
final class HotKeys {
    static let shared = HotKeys()

    private var handlers: [UInt32: (down: () -> Void, up: () -> Void)] = [:]
    private var refs: [EventHotKeyRef?] = []
    private var installed = false

    /// `modifiers` uses Carbon's flags (optionKey, shiftKey, cmdKey, controlKey).
    func register(id: UInt32, keyCode: Int, modifiers: Int, down: @escaping () -> Void, up: @escaping () -> Void = {}) {
        install()
        handlers[id] = (down, up)
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x4153_5452), id: id)   // 'ASTR'
        RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), hotKeyID, GetApplicationEventTarget(), 0, &ref)
        refs.append(ref)
    }

    fileprivate func fire(_ id: UInt32, pressed: Bool) {
        guard let handler = handlers[id] else { return }
        pressed ? handler.down() : handler.up()
    }

    private func install() {
        guard !installed else { return }
        installed = true
        var kinds = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hotKey = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKey)
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            let id = hotKey.id
            DispatchQueue.main.async { MainActor.assumeIsolated { HotKeys.shared.fire(id, pressed: pressed) } }
            return noErr
        }, 2, &kinds, nil, nil)
    }
}

/// Mac notifications for reminders and camera alerts.
enum Notifier {
    static func askPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content,
                                                                     trigger: nil))
    }
}

/// Start Astra when you log in.
enum LoginItem {
    static var isOn: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Astra: login item change failed: \(error)")
        }
    }
}
