import Foundation

/// Everything that can go wrong, in words worth showing.
enum EstimateError: LocalizedError, Equatable {
    case noKey, badKey, noCredit, offline, timedOut, busy, unreadablePhoto, unreadableAnswer, declined
    case astraUnreachable
    case astra(String), server(String)

    var errorDescription: String? {
        switch self {
        case .noKey: "No API key yet, and the app isn't connected to Astra. Add an Anthropic API key in Settings."
        case .badKey: "Anthropic didn't accept your API key. Check it in Settings."
        case .noCredit: "Your Anthropic account is out of credit. Add some in the Claude Console, then try again."
        case .offline: "Couldn't reach Claude. Check your internet connection and try again."
        case .timedOut: "Claude took too long to answer. Try again."
        case .busy: "Claude is busy right now. Wait a moment and try again."
        case .unreadablePhoto: "That photo couldn't be read. Try another one."
        case .unreadableAnswer: "Claude's answer wasn't in the expected form. Try again."
        case .declined: "Claude declined to look at this photo. Try another one."
        case .astraUnreachable: "Can't reach Astra. Turn on Tailscale here, check that the Linux laptop is running, and try again."
        case .astra(let message): message
        case .server(let message): "Something went wrong: \(message)"
        }
    }

    var isAboutKey: Bool { self == .noKey || self == .badKey }
}

/// Talks to the Anthropic API directly. There is no Swift SDK, so this is plain HTTPS.
struct ClaudeClient: Sendable {
    static let model = "claude-opus-5-6"

    var session = URLSession.shared
    var key: @Sendable () -> String? = { Keychain.readKey() }

    private static var base: URL {
        #if DEBUG
        // Lets the simulator talk to a stand-in server while testing.
        if let test = ProcessInfo.processInfo.environment["CLAUDE_BASE_URL"], let url = URL(string: test) { return url }
        #endif
        return URL(string: "https://api.anthropic.com")!
    }

    func estimate(photo: Data, library: [KnownFood], followUp: FollowUp? = nil) async throws -> Estimate {
        let body: [String: Any] = [
            "model": Self.model,
            "max_tokens": 16000,
            "system": EstimatePrompt.system,
            "output_config": [
                "effort": "medium",
                "format": ["type": "json_schema", "schema": EstimatePrompt.schema],
            ],
            "messages": [[
                "role": "user",
                "content": [
                    ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg",
                                                 "data": photo.base64EncodedString()]],
                    ["type": "text", "text": EstimatePrompt.userText(library: library, followUp: followUp)],
                ],
            ]],
        ]
        var request = try makeRequest("v1/messages")
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
        return try Self.parse(try await send(request))
    }

    /// Asks for the model list, which costs nothing, to see whether the key works.
    func checkKey() async throws {
        _ = try await send(try makeRequest("v1/models"))
    }

    private func makeRequest(_ path: String) throws -> URLRequest {
        guard let key = key() else { throw EstimateError.noKey }
        var request = URLRequest(url: Self.base.appending(path: path), timeoutInterval: 90)
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        return request
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            switch error.code {
            case .cancelled: throw CancellationError()
            case .timedOut: throw EstimateError.timedOut
            default: throw EstimateError.offline
            }
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Self.failure(status: status, data: data) }
        return data
    }

    static func failure(status: Int, data: Data) -> EstimateError {
        struct Failure: Decodable {
            struct Detail: Decodable { let message: String }
            let error: Detail
        }
        let message = (try? JSONDecoder().decode(Failure.self, from: data))?.error.message
        if let message, message.localizedCaseInsensitiveContains("credit balance") { return .noCredit }
        return switch status {
        case 401, 403: .badKey
        case 429, 500...599: .busy
        default: .server(message ?? "error \(status)")
        }
    }

    /// Digs the estimate out of a Messages API reply.
    static func parse(_ data: Data) throws -> Estimate {
        struct Reply: Decodable {
            struct Block: Decodable { let type: String; let text: String? }
            let content: [Block]
            let stop_reason: String?
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw EstimateError.unreadableAnswer }
        if reply.stop_reason == "refusal" { throw EstimateError.declined }
        guard reply.stop_reason == "end_turn",
              let text = reply.content.last(where: { $0.type == "text" })?.text,
              let estimate = try? JSONDecoder().decode(Estimate.self, from: Data(text.utf8))
        else { throw EstimateError.unreadableAnswer }
        return estimate.tidied
    }
}
