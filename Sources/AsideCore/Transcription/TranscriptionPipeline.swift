import Foundation

/// End-to-end at stop: ASR both tracks + diarize the system track → labeled markdown
/// + speaker roster. Mic = "You"; system speakers become "Speaker 1/2" via overlap merge.
public struct TranscriptionPipeline {
    let asr: any SpeechTranscriber
    let diarizer: DiarizationEngine

    public init(asr: any SpeechTranscriber = ASREngine(), diarizer: DiarizationEngine = DiarizationEngine()) {
        self.asr = asr
        self.diarizer = diarizer
    }

    public struct Output: Sendable {
        public let markdown: String
        public let speakers: [String]
    }

    public func run(title: String, startedAt: Date,
                    micURL: URL, systemURL: URL,
                    keyMoments: [KeyMoment]) async throws -> Output {
        // Diarization (separate engine) runs concurrently with the two ASR passes.
        async let spans = diarizer.diarize(fileURL: systemURL)
        let micSegs = try await asr.transcribe(fileURL: micURL, defaultSpeaker: "You")
        let sysSegs = try await asr.transcribe(fileURL: systemURL, defaultSpeaker: "Them")
        let labeledSys = TranscriptMerger.assignSpeakers(systemSegments: sysSegs, spans: try await spans)
        let all = micSegs + labeledSys
        let markdown = TranscriptMerger.render(title: title, startedAt: startedAt,
                                               segments: all, keyMoments: keyMoments)
        return Output(markdown: markdown, speakers: TranscriptMerger.speakerRoster(all))
    }
}
