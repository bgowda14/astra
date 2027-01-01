import Foundation

/// Asks Astra for an estimate. Astra uses its own API key on the Linux laptop, so this phone needs none.
struct AstraClient: Sendable {
    let server: URL
    var session = URLSession.shared

    func estimate(photo: Data, library: [KnownFood], followUp: FollowUp? = nil) async throws -> Estimate {
        var request = URLRequest(url: server.appending(path: "me/food/estimate"), timeoutInterval: 90)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "photo": photo.base64EncodedString(),
            "instructions": EstimatePrompt.system,
            "request": EstimatePrompt.userText(library: library, followUp: followUp),
            "schema": EstimatePrompt.schema,
        ] as [String: Any])
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            switch error.code {
            case .cancelled: throw CancellationError()
            case .timedOut: throw EstimateError.astra("Astra took too long to answer. Try again.")
            default: throw EstimateError.astraUnreachable
            }
        }
        return try Self.parse(data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    static func parse(_ data: Data, status: Int) throws -> Estimate {
        struct Reply: Decodable { let estimate: Estimate }
        struct Refusal: Decodable { let error: String }
        if status == 200 {
            guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
                throw EstimateError.astra("Astra's answer wasn't in the expected form. Try again.")
            }
            return reply.estimate.tidied
        }
        let reason = (try? JSONDecoder().decode(Refusal.self, from: data))?.error
        throw EstimateError.astra(reason ?? "Astra couldn't get an estimate (error \(status)). Try again.")
    }
}
