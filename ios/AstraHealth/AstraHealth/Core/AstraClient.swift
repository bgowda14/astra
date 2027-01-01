import Foundation

/// Asks Astra, on the Linux laptop, for estimates and about the diary. Astra uses its own API key, so this phone needs none.
struct AstraClient: Sendable {
    let server: URL
    var session = URLSession.shared

    func estimate(photo: Data, library: [KnownFood], followUp: FollowUp? = nil) async throws -> Estimate {
        let (data, status) = try await post("me/food/estimate", wait: 90, late: "Try again.", [
            "photo": photo.base64EncodedString(),
            "instructions": EstimatePrompt.system,
            "request": EstimatePrompt.userText(library: library, followUp: followUp),
            "schema": EstimatePrompt.schema,
        ])
        return try Self.parse(data, status: status)
    }

    struct Answer: Decodable { let reply: String; let asks: Bool }

    /// Tells Astra something about the diary, in your own words.
    func say(_ text: String) async throws -> Answer {
        let (data, status) = try await post("me/food/say", wait: 60,
                                            late: "Check the diary before you say it again.", ["text": text])
        if status == 200, let answer = try? JSONDecoder().decode(Answer.self, from: data) { return answer }
        throw EstimateError.astra(Self.reason(in: data) ?? "Astra couldn't answer (error \(status)). Try again.")
    }

    private func post(_ path: String, wait: TimeInterval, late: String, _ body: [String: Any]) async throws -> (Data, Int) {
        var request = URLRequest(url: server.appending(path: path), timeoutInterval: wait)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
        do {
            let (data, response) = try await session.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch let error as URLError {
            switch error.code {
            case .cancelled: throw CancellationError()
            case .timedOut, .networkConnectionLost: throw EstimateError.astra("Astra took too long to answer. \(late)")
            default: throw EstimateError.astraUnreachable
            }
        }
    }

    private static func reason(in data: Data) -> String? {
        struct Refusal: Decodable { let error: String }
        return (try? JSONDecoder().decode(Refusal.self, from: data))?.error
    }

    static func parse(_ data: Data, status: Int) throws -> Estimate {
        struct Reply: Decodable { let estimate: Estimate }
        if status == 200 {
            guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
                throw EstimateError.astra("Astra's answer wasn't in the expected form. Try again.")
            }
            return reply.estimate.tidied
        }
        throw EstimateError.astra(reason(in: data) ?? "Astra couldn't get an estimate (error \(status)). Try again.")
    }
}
