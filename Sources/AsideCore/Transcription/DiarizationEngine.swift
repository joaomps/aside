import FluidAudio
import Foundation

/// On-device speaker diarization (FluidAudio offline VBx pipeline). Loads models once
/// (first run downloads from HuggingFace), then labels a recording into speaker spans.
public actor DiarizationEngine {
    private var manager: OfflineDiarizerManager?

    public init() {}

    public var isLoaded: Bool { manager != nil }

    public func ensureLoaded() async throws {
        if manager != nil { return }
        // FluidAudio 0.18.2 flipped the default to overlapping segments; TranscriptMerger
        // assigns one speaker per ASR segment, so keep the exclusive (pre-0.18.2) behaviour.
        var cfg = OfflineDiarizerConfig()
        cfg.postProcessing.exclusiveSegments = true
        let m = OfflineDiarizerManager(config: cfg)
        try await m.prepareModels()
        manager = m
        DebugLog.log("diarize: models loaded")
    }

    /// Diarize a finished recording. The URL overload resamples to 16 kHz mono internally.
    /// `embeddings`: raw speaker id → mean 256-d voice embedding (for SpeakerLibrary).
    public func diarize(fileURL: URL) async throws -> (spans: [SpeakerSpan], embeddings: [String: [Float]]) {
        try await ensureLoaded()
        guard let manager else { throw AsideError("diarizer not loaded") }
        let result = try await manager.process(fileURL)
        let spans = result.segments.map {
            SpeakerSpan(rawSpeakerId: $0.speakerId,
                        start: Double($0.startTimeSeconds),
                        end: Double($0.endTimeSeconds))
        }
        DebugLog.log("diarize: \(fileURL.lastPathComponent) \(spans.count) spans")
        return (spans, result.speakerDatabase ?? [:])
    }
}
