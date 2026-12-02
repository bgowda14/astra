import Foundation

/// Where the server is and the owner's key. Nothing personal lives in the repo:
/// both come from ~/.astra, written by mac/install.sh (the same files Claude Code's
/// brain link uses). `defaults write app.astra.desktop AstraServer http://host:8000`
/// overrides the address.
enum AstraSettings {
    static let folder = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".astra")

    private static func read(_ name: String) -> String? {
        let text = (try? String(contentsOf: folder.appending(path: name), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text?.isEmpty == false ? text : nil
    }

    /// The server's host and port.
    static var server: (host: String, port: Int)? {
        let text = UserDefaults.standard.string(forKey: "AstraServer") ?? read("brain-url")
        guard let text, let url = URL(string: text), let host = url.host() else { return nil }
        return (host, url.port ?? 8000)
    }

    /// The owner's key: proves to the server that this Mac is the owner's.
    static var ownerKey: String? { read("brain-token") }

    static var webSocketURL: URL? {
        server.flatMap { URL(string: "ws://\($0.host):\($0.port)/ws") }
    }

    static func http(_ path: String) -> URL? {
        server.flatMap { URL(string: "http://\($0.host):\($0.port)\(path)") }
    }
}
