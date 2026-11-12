import FluidAudio
import Foundation

/// Speech translation of a finished session with Canary 1B v2 (FluidAudio, en ↔ 24 European
/// languages). Each track is split at VAD pauses into ≤ 14 s utterances (Canary's window is
/// 15 s; FluidAudio warns overlap chunking breaks translations), each utterance is translated,
/// and system-track speakers are taken from the original transcript at that time. Loads the
/// model per call (~573 MB int4, first run downloads) and frees it after.
public enum SessionTranslator {
    struct Line: Equatable {
        let offset: Double
        let speaker: String
    }

    private static let lineRegex = try! NSRegularExpression(pattern: #"^\[(\d+):(\d\d):(\d\d)\] \*\*(.+?):\*\* "#)

    /// "[hh:mm:ss] **Speaker:** text" lines of a rendered transcript.
    static func lines(_ markdown: String) -> [Line] {
        markdown.components(separatedBy: "\n").compactMap { l in
            guard let m = lineRegex.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)) else { return nil }
            func g(_ k: Int) -> String { String(l[Range(m.range(at: k), in: l)!]) }
            return Line(offset: Double(g(1))! * 3600 + Double(g(2))! * 60 + Double(g(3))!, speaker: g(4))
        }
    }

    /// System-track speaker talking at `t`: the last non-"You" line starting by then
    /// (timecodes are whole seconds, hence the 1 s slack).
    static func speaker(at t: Double, in lines: [Line]) -> String {
        lines.last { $0.speaker != "You" && $0.offset <= t + 1 }?.speaker
            ?? lines.first { $0.speaker != "You" }?.speaker ?? "Them"
    }

    /// Translated segments for both tracks, ready for `TranscriptMerger.render`.
    /// `source`/`target`: ISO codes, one of them "en".
    public static func translate(transcript: String, micURL: URL, systemURL: URL,
                                 source: String, target: String) async throws -> [TranscriptSegment] {
        guard let src = CanaryLanguage(rawValue: source), let dst = CanaryLanguage(rawValue: target) else {
            throw AsideError("Canary: unsupported language \(source)→\(target)")
        }
        var precision = CanaryPrecision.fp16
        if #available(macOS 15, *) { precision = .int4 }
        let canary = try await CanaryManager.load(precision: precision, source: src, target: dst)
        let vad = try await VadManager()
        let split = VadSegmentationConfig(minSilenceDuration: 0.5, maxSpeechDuration: 14)
        let ls = lines(transcript)
        let converter = AudioConverter()

        var out: [TranscriptSegment] = []
        for (url, isMic) in [(micURL, true), (systemURL, false)] {
            let audio = try converter.resampleAudioFile(url)
            for seg in try await vad.segmentSpeech(audio, config: split) {
                let a = seg.startSample(sampleRate: 16_000), b = min(seg.endSample(sampleRate: 16_000), audio.count)
                guard b > a else { continue }
                let text = try await canary.transcribe(audio: Array(audio[a..<b]))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                out.append(TranscriptSegment(offsetSeconds: seg.startTime, endSeconds: seg.endTime,
                                             speaker: isMic ? "You" : speaker(at: seg.startTime, in: ls), text: text))
            }
        }
        DebugLog.log("translate: \(out.count) utterance(s) \(source)→\(target)")
        return out
    }

    public static func selfCheck() {
        let md = "# T\n\n[00:00:05] **You:** olá\n[00:00:06] **Speaker 1:** bom dia\n[00:00:09] **You:** tudo\n[00:01:00] **Speaker 2:** fim\n> ⭐ **[00:00:07] Key moment:** x"
        let ls = lines(md)
        precondition(ls.count == 4 && ls[3] == Line(offset: 60, speaker: "Speaker 2"), "translate: line parse")
        precondition(speaker(at: 2, in: ls) == "Speaker 1" && speaker(at: 30, in: ls) == "Speaker 1"
                     && speaker(at: 59.5, in: ls) == "Speaker 2", "translate: speaker at time")
    }
}
