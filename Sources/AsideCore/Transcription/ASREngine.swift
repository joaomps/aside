import AVFoundation
import FluidAudio
import Foundation

/// On-device batch ASR (FluidAudio Parakeet TDT). Loads CoreML models once (first run
/// downloads from HuggingFace), then transcribes a file into timestamped TranscriptSegments.
/// FluidAudio returns per-TOKEN timings (no segment type), so we group tokens into
/// readable lines on long gaps / terminal punctuation.
public actor ASREngine: SpeechTranscriber {
    private var manager: AsrManager?
    private let version: AsrModelVersion
    private let booster: VocabularyBooster?

    public init(version: AsrModelVersion = .v3, booster: VocabularyBooster? = nil) {
        self.version = version
        self.booster = booster
    }

    /// Convenience that keeps FluidAudio's enum out of the app layer.
    public init(englishOnly: Bool, booster: VocabularyBooster? = nil) {
        self.init(version: englishOnly ? .v2 : .v3, booster: booster)
    }

    public var isLoaded: Bool { manager != nil }

    /// `progress` reports download fraction [0,1]; called on an unspecified queue.
    public func ensureLoaded(progress: (@Sendable (Double) -> Void)? = nil) async throws {
        if manager != nil { return }
        let handler: ProgressHandler? = progress.map { cb in
            { (p: DownloadProgress) in cb(p.fractionCompleted) }
        }
        let models = try await AsrModels.downloadAndLoad(version: version, progressHandler: handler)
        let m = AsrManager(config: .default)
        try await m.loadModels(models)
        manager = m
        DebugLog.log("asr: models loaded (\(version))")
    }

    public func transcribe(fileURL: URL, defaultSpeaker: String) async throws -> [TranscriptSegment] {
        try await ensureLoaded()
        guard let manager else { throw AsideError("ASR not loaded") }
        var state = try TdtDecoderState()
        let result = try await manager.transcribe(fileURL, decoderState: &state, language: nil)
        DebugLog.log("asr: \(fileURL.lastPathComponent) \(result.text.count) chars / \(result.tokenTimings?.count ?? 0) tokens")
        let segs = Self.segments(from: result, speaker: defaultSpeaker)
        guard let booster, await booster.isActive else { return segs }
        let samples = try AudioConverter().resampleAudioFile(fileURL)
        return VocabularyBooster.apply(await booster.replacements(result: result, samples: samples, unified: false), to: segs)
    }

    /// Group per-token timings into sentence-ish lines.
    /// `pauseGap`: silence that ends a line. Nemotron emits tokens in bursts (emission
    /// times, not alignment), so it needs a wider gap than Parakeet TDT.
    static func segments(from result: ASRResult, speaker: String, pauseGap: Double = 0.6) -> [TranscriptSegment] {
        guard let tokens = result.tokenTimings, !tokens.isEmpty else {
            let text = clean(result.text)
            return text.isEmpty ? [] :
                [TranscriptSegment(offsetSeconds: 0, endSeconds: result.duration, speaker: speaker, text: text)]
        }

        var out: [TranscriptSegment] = []
        var curText = ""
        var curStart = tokens[0].startTime
        var curEnd = tokens[0].endTime
        var lastEnd = tokens[0].startTime

        func flush() {
            let text = clean(curText)
            if !text.isEmpty {
                out.append(TranscriptSegment(offsetSeconds: curStart, endSeconds: curEnd, speaker: speaker, text: text))
            }
            curText = ""
        }

        for t in tokens {
            // Break a line on a natural pause, a long monologue, or a wide line — so a
            // meeting produces readable, scannable timestamps instead of one wall of text.
            if !curText.isEmpty {
                let gap = t.startTime - lastEnd
                let lineDuration = curEnd - curStart
                if gap > pauseGap || lineDuration > 8.0 || clean(curText).count > 140 {
                    flush()
                }
            }
            if curText.isEmpty { curStart = t.startTime }
            curText += t.token
            curEnd = t.endTime
            lastEnd = t.endTime
            let trimmed = clean(curText)
            if let last = trimmed.last, ".?!".contains(last), trimmed.count > 8 { flush() }
        }
        flush()
        return out
    }

    /// SentencePiece ▁ → space; collapse runs; drop orphaned LEADING punctuation (the model
    /// places the pause-gap before the period, so a split can strand it at the next line's start).
    static func clean(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "\u{2581}", with: " ")
            .split(whereSeparator: { $0 == " " })
            .joined(separator: " ")
        while let f = t.first, " .,;:!?".contains(f) { t.removeFirst() }
        return t
    }
}
