import Foundation

/// Where your server is, and your name. They come from Config.xcconfig (your own
/// values from Local.xcconfig, which isn't in git), by way of Info.plist.
nonisolated enum AstraConfig {
    private static func value(_ key: String) -> String? {
        let text = (Bundle.main.object(forInfoDictionaryKey: key) as? String)?.trimmingCharacters(in: .whitespaces)
        return text?.isEmpty == false ? text : nil
    }

    /// The server over Tailscale.
    static var serverHost: String { value("AstraServerHost") ?? "localhost" }
    /// The server on its own Wi-Fi, for phones without Tailscale.
    static var homeHost: String? { value("AstraHomeHost") }
    /// The server on the home router.
    static var lanHost: String? { value("AstraLanHost") }
    /// The server's Tailscale name, used for private notes.
    static var notesHost: String { value("AstraNotesHost") ?? serverHost }
    static var ownerName: String? { value("AstraOwnerName") }
    /// Calendar events with this word in the title stand out.
    static var highlightWord: String? { value("AstraHighlightWord") }
    /// astra-core's addresses, best first.
    static var serverHosts: [String] { [serverHost, homeHost].compactMap { $0 } }
}
