import Foundation

/// The conversation with Astra about what you ate.
@MainActor @Observable
final class Talk {
    struct Line: Identifiable, Equatable {
        let id = UUID()
        let isMine: Bool
        let text: String
    }

    private(set) var lines: [Line] = []
    private(set) var isThinking = false
    /// Astra wants a yes before it deletes something.
    private(set) var asks = false
    private(set) var problem: String?

    /// Sends one thing you said. Returns Astra's answer, or nil if it didn't get through.
    @discardableResult
    func say(_ text: String) async -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isThinking else { return nil }
        let mine = Line(isMine: true, text: text)
        lines.append(mine)
        (isThinking, asks, problem) = (true, false, nil)
        defer { isThinking = false }
        do {
            guard let server = Syncer.shared.server else { throw EstimateError.astra("The app isn't connected to Astra.") }
            // Astra should know about anything just changed here, and the diary shows its changes right after.
            await Syncer.shared.sync()
            if Syncer.shared.problem != nil, !Syncer.shared.isSyncing { throw EstimateError.astraUnreachable }
            let reply = try await AstraClient(server: server).say(text)
            lines.append(Line(isMine: false, text: reply.reply))
            asks = reply.asks
            await Syncer.shared.sync()
            return reply.reply
        } catch {
            lines.removeAll { $0 == mine }
            problem = error.localizedDescription
            await Syncer.shared.sync()
            return nil
        }
    }
}
