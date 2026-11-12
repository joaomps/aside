import FluidAudio
import Foundation

/// Multilingual batch ASR: NVIDIA Nemotron Unified 0.6B (25 European languages incl.
/// Portuguese) via FluidAudio's UnifiedAsrManager. fp16 encoder — int8 lost accuracy in
/// FluidAudio's conversion checks. Same token→line grouping as Parakeet (`ASREngine.segments`).
public actor NemotronEngine: SpeechTranscriber {
    private var manager: UnifiedAsrManager?
    public let language: String
    private let booster: VocabularyBooster?

    /// `language`: ISO code ("pt", "en", …) or "auto". Unknown codes fall back to auto.
    public init(language: String = "auto", booster: VocabularyBooster? = nil) {
        self.language = language
        self.booster = booster
    }

    static let pauseGap = 1.5

    public static func config(language: String) -> UnifiedConfig {
        UnifiedConfig(family: .nemotronMultilingual(NemotronUnifiedLanguage(rawValue: language) ?? .auto))
    }

    public func ensureLoaded(progress: (@Sendable (Double) -> Void)? = nil) async throws {
        if manager != nil { return }
        let handler: ProgressHandler? = progress.map { cb in
            { (p: DownloadProgress) in cb(p.fractionCompleted) }
        }
        let m = UnifiedAsrManager(config: Self.config(language: language), encoderPrecision: .fp16)
        try await m.loadModels(progressHandler: handler)
        manager = m
        DebugLog.log("asr: nemotron unified loaded (lang=\(language))")
    }

    public func transcribe(fileURL: URL, defaultSpeaker: String) async throws -> [TranscriptSegment] {
        try await ensureLoaded()
        guard let manager else { throw AsideError("Nemotron not loaded") }
        let samples = try AudioConverter().resampleAudioFile(fileURL)
        let result = try await manager.transcribeDetailed(samples)
        DebugLog.log("asr: nemotron \(fileURL.lastPathComponent) \(result.text.count) chars / \(result.tokenTimings?.count ?? 0) tokens")
        let segs = ASREngine.segments(from: result, speaker: defaultSpeaker, pauseGap: Self.pauseGap)
        guard let booster else { return segs }
        return VocabularyBooster.apply(await booster.replacements(result: result, samples: samples, unified: true), to: segs)
    }
}
