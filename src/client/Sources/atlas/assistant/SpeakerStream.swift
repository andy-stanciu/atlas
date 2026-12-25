import Foundation

/// Streams one recorded segment to the tool server for speaker ID. Chunks are
/// sent one at a time so they arrive in order.
final class SpeakerStream: @unchecked Sendable {
    let segmentID: Int
    private let sessionID: String
    private let client: any SpeakerIdentifying
    private let lock = NSLock()
    private var buffer = Data()
    private var chain: Task<Void, Never> = Task {}

    init(sessionID: String, segmentID: Int, client: any SpeakerIdentifying) {
        self.sessionID = sessionID
        self.segmentID = segmentID
        self.client = client
    }

    func append(_ pcm: Data) {
        lock.withLock {
            buffer.append(pcm)
            if buffer.count >= Config.speakerChunkBytes {
                sendBuffer()
            }
        }
    }

    /// Sends what's left and waits until the server has everything.
    func finish() async {
        let pending = lock.withLock { () -> Task<Void, Never> in
            sendBuffer()
            return chain
        }
        await pending.value
    }

    private func sendBuffer() {
        guard !buffer.isEmpty else {
            return
        }
        let chunk = buffer
        buffer = Data()
        let previous = chain
        chain = Task { [client, sessionID, segmentID] in
            await previous.value
            do {
                try await client.appendAudio(
                    sessionID: sessionID, segmentID: segmentID, pcm: chunk)
            } catch {
                Log.speaker("audio upload failed: \(error.localizedDescription)")
            }
        }
    }
}
