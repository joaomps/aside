import Foundation

/// End-to-end at stop: ASR both tracks + diarize the system track → labeled markdown
/// + speaker roster. Mic = "You"; system speakers become "Speaker 1/2" via overlap merge.
public struct TranscriptionPipeline {
    let asr: any SpeechTranscriber
    let diarizer: DiarizationEngine
    let library: SpeakerLibrary?

    /// `library`: known voices; matching system speakers get their name instead of "Speaker N".
    public init(asr: any SpeechTranscriber = ASREngine(), diarizer: DiarizationEngine = DiarizationEngine(),
                library: SpeakerLibrary? = nil) {
        self.asr = asr
        self.diarizer = diarizer
        self.library = library
    }

    public struct Output: Sendable {
        public let markdown: String
        public let speakers: [String]
        /// Speaker label → voice embedding, saved per session so speakers can be named later.
        public let voices: [String: [Float]]
    }

    public func run(title: String, startedAt: Date,
                    micURL: URL, systemURL: URL,
                    keyMoments: [KeyMoment]) async throws -> Output {
        // Diarization (separate engine) runs concurrently with the two ASR passes.
        async let diarization = diarizer.diarize(fileURL: systemURL)
        let micSegs = try await asr.transcribe(fileURL: micURL, defaultSpeaker: "You")
        let sysSegs = try await asr.transcribe(fileURL: systemURL, defaultSpeaker: "Them")
        let d = try await diarization
        let (labeledSys, labels) = TranscriptMerger.assignSpeakers(
            systemSegments: sysSegs, spans: d.spans, names: library?.names(for: d.embeddings) ?? [:])
        let all = micSegs + labeledSys
        let markdown = TranscriptMerger.render(title: title, startedAt: startedAt,
                                               segments: all, keyMoments: keyMoments)
        let voices = labels.reduce(into: [String: [Float]]()) { acc, kv in acc[kv.value] = d.embeddings[kv.key] }
        return Output(markdown: markdown, speakers: TranscriptMerger.speakerRoster(all), voices: voices)
    }
}
