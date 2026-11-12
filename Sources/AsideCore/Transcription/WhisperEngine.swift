import Foundation
import WhisperKit

/// "Best" transcript engine — WhisperKit large-v3-turbo (CoreML/ANE). Higher accuracy than
/// Parakeet on messy meeting audio; slower but irrelevant for batch on Apple silicon.
/// WhisperKit already returns time-stamped segments, so no token-grouping is needed.
/// (Parakeet stays the live-recap engine; this is the saved-transcript option.)
public actor WhisperEngine: SpeechTranscriber {
    private var pipe: WhisperKit?
    private let model: String

    public init(model: String = "large-v3-v20240930_turbo") { self.model = model }

    public var isLoaded: Bool { pipe != nil }

    public func ensureLoaded(progress: (@Sendable (Double) -> Void)? = nil) async throws {
        if pipe != nil { return }
        // WhisperKit downloads the named model from HuggingFace on first init, then caches it.
        pipe = try await WhisperKit(WhisperKitConfig(model: model))
        DebugLog.log("asr(whisper): model loaded (\(model))")
    }

    public func transcribe(fileURL: URL, defaultSpeaker: String) async throws -> [TranscriptSegment] {
        try await ensureLoaded()
        guard let pipe else { throw AsideError("WhisperKit not loaded") }
        let results = try await pipe.transcribe(audioPath: fileURL.path)
        let segments = results.flatMap { $0.segments }
        DebugLog.log("asr(whisper): \(fileURL.lastPathComponent) \(segments.count) segments")
        return segments.compactMap { seg in
            // Strip Whisper special/timestamp tokens (<|startoftranscript|>, <|en|>, <|3.32|>, …).
            let text = seg.text
                .replacingOccurrences(of: "<\\|[^|]*\\|>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return TranscriptSegment(offsetSeconds: Double(seg.start),
                                     endSeconds: Double(seg.end),
                                     speaker: defaultSpeaker, text: text)
        }
    }
}
