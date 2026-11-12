import Foundation

/// Common interface for the batch transcription engines so the pipeline can swap between
/// FluidAudio Parakeet (fast) and WhisperKit large-v3-turbo (best) without other changes.
public protocol SpeechTranscriber: Sendable {
    /// Load models if needed; `progress` reports download fraction [0,1] when available.
    func ensureLoaded(progress: (@Sendable (Double) -> Void)?) async throws
    /// Transcribe a file into timestamped segments labeled with `defaultSpeaker`.
    func transcribe(fileURL: URL, defaultSpeaker: String) async throws -> [TranscriptSegment]
}
