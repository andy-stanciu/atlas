import Foundation

/// The tool server's speaker sessions: one per conversation. Audio is streamed
/// while the user talks, so identifying them at the end of a turn is quick.
final class SpeakerClient: @unchecked Sendable {
    func appendAudio(sessionID: String, segmentID: Int, pcm: Data) async throws {
        _ = try await post(
            "sessions/\(sessionID)/segments/\(segmentID)/audio",
            body: pcm,
            contentType: "application/octet-stream"
        )
    }

    func identify(sessionID: String, segmentIDs: [Int]) async throws -> SpeakerReport {
        let data = try await post(
            "sessions/\(sessionID)/identify",
            body: try JSONEncoder().encode(["segments": segmentIDs])
        )
        var report = try JSONDecoder().decode(SpeakerReport.self, from: data)
        report.raw = data
        return report
    }

    /// Lets the server learn from the conversation. Returns what it did.
    func endSession(_ sessionID: String) async throws -> Data {
        try await post("sessions/\(sessionID)/end")
    }

    func markNameAsked(sessionID: String, voice: Int) async throws {
        _ = try await post("sessions/\(sessionID)/voices/\(voice)/asked")
    }

    private func post(
        _ path: String,
        body: Data = Data(),
        contentType: String = "application/json"
    ) async throws -> Data {
        var request = URLRequest(
            url: Config.toolServerURL.appendingPathComponent("speaker/\(path)"))
        request.httpMethod = "POST"
        request.timeoutInterval = Config.speakerIdentificationTimeout
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, 200..<300 ~= http.statusCode else {
            throw NSError(
                domain: "SpeakerClient",
                code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "\(path) failed: \(String(decoding: data, as: UTF8.self))"
                ]
            )
        }
        return data
    }
}
