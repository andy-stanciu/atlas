import Foundation
import QuartzCore

enum SpeechPlaybackOutcome: Equatable {
    case completed
    case interrupted
    case notStarted
    case failed
}

enum PlaybackPurpose: Equatable {
    /// "One sec…" while the reply generates. Doesn't count as responding.
    case thinkingFiller
    /// Atlas's reply to the user.
    case response
    /// A turn Atlas started on its own (e.g. asking a new speaker's name).
    case proactive
    /// A reminder or announcement.
    case scheduledSpeech

    /// Atlas started talking unprompted, so a short grace period protects it
    /// from being cut off by noise (or by the tail of the user's last words).
    var hasInterruptGracePeriod: Bool {
        self == .proactive || self == .scheduledSpeech
    }
}

/// Synthesizes sentences on the TTS server. Synthesis is serialized on
/// `queue`, and skipped for sentences whose turn went stale while waiting.
final class AudioPlayback: @unchecked Sendable {
    private let tts: any SpeechSynthesizing
    private let queue: DispatchQueue

    init(tts: any SpeechSynthesizing, queue: DispatchQueue) {
        self.tts = tts
        self.queue = queue
    }

    /// Returns 24 kHz s16le PCM scaled to the speaking volume. Throws
    /// CancellationError if `isCurrent` turns false before synthesis starts.
    func synthesize(
        _ text: String,
        isCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws -> Data {
        try Task.checkCancellation()

        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [tts] in
                guard isCurrent() else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                do {
                    let startedAt = CACurrentMediaTime()
                    let pcm = try tts.synthesize(text: text)
                    let elapsed = CACurrentMediaTime() - startedAt

                    Log.timing(
                        "TTS sentence: "
                            + "\(String(format: "%.3f", elapsed)) s"
                    )

                    continuation.resume(returning: Self.scalePCM(pcm))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Applies speakingVolume to 24 kHz s16le PCM from the TTS server.
    /// The server sends native-rate audio, so no resampling is needed.
    private static func scalePCM(_ pcm: Data) -> Data {
        var output = Data(capacity: pcm.count)
        pcm.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for sample in samples {
                let scaled = max(
                    -32768,
                    min(
                        32767,
                        Int32(
                            (Float(sample) * Config.speakingVolume)
                                .rounded()
                        )
                    )
                )
                var value = Int16(scaled).littleEndian
                withUnsafeBytes(of: &value) {
                    output.append(contentsOf: $0)
                }
            }
        }
        return output
    }
}
