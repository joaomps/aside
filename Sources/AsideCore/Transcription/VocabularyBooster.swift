import FluidAudio
import Foundation

/// CTC vocabulary boosting (FluidAudio): after ASR, a small Parakeet CTC model (110M) re-listens
/// for the Preferences dictionary terms and swaps misheard spans for them. Terms come from the
/// same `aside.dictionary` rules the dictation formatter uses ("misheard -> Right" or a bare
/// word). No terms → no-op (the CTC model is never downloaded). Any failure → no-op.
public actor VocabularyBooster {
    private let rules: @Sendable () -> String
    private var ctc: CtcModels?
    private var cached: (key: String, session: VocabularyBoostingSession)?

    /// `rules` is read on every call, so Preferences edits apply without rebuilding engines.
    public init(rules: @escaping @Sendable () -> String) { self.rules = rules }

    public var isActive: Bool { !Self.terms(from: rules()).isEmpty }

    /// `unified`: Nemotron Unified output (ITN'd text) uses FluidAudio's ITN rescorer config.
    /// Returns (misheard, replacement) pairs to apply with `apply(_:to:)`: the explicit
    /// `misheard -> Right` rules (homophones CTC can't tell apart) plus CTC rescoring hits.
    func replacements(result: ASRResult, samples: [Float], unified: Bool) async -> [(String, String)] {
        let text = rules()
        let explicit = DictationFormatter.rules(from: text).filter { $0.0.caseInsensitiveCompare($0.1) != .orderedSame }
        let terms = Self.terms(from: text)
        guard let timings = result.tokenTimings, !timings.isEmpty, !terms.isEmpty else { return explicit }
        do {
            let key = "\(unified)|\(text)"
            if cached?.key != key {
                if ctc == nil {
                    ctc = try await CtcModels.downloadAndLoad(variant: .ctc110m)
                    DebugLog.log("vocab: ctc110m loaded")
                }
                guard let ctc else { return explicit }
                // cbw 0 + minSimilarity 0.7 (FluidAudio's dictation setting): a term must win on
                // acoustics alone. The default cbw 4.5 rewrote "Kubernetes" → a term in tests.
                let s = try await VocabularyBoostingSession(
                    vocabulary: CustomVocabularyContext(terms: terms), ctcModels: ctc,
                    config: unified ? VocabularyBoostingSession.itnDefaultConfig : nil,
                    thresholds: .init(cbw: 0, minSimilarity: 0.7))
                cached = (key, s)
            }
            guard let out = await cached?.session.rescore(text: result.text, tokenTimings: timings, audioSamples: samples)
            else { return explicit }
            let edge = CharacterSet.punctuationCharacters.union(.whitespaces)
            let pairs = out.replacements.compactMap { r in
                r.shouldReplace ? r.replacementWord.map {
                    (r.originalWord.trimmingCharacters(in: edge), $0.trimmingCharacters(in: edge))
                } : nil
            }.filter { !$0.0.isEmpty && !$0.1.isEmpty }
            DebugLog.log("vocab: \(pairs.count) replacement(s) \(pairs.map { "\($0.0)→\($0.1)" })")
            return explicit + pairs
        } catch {
            DebugLog.log("vocab: FAILED \(error)")
            return explicit
        }
    }

    /// Dictionary rules → CTC terms. Rules sharing a target collapse into one term whose
    /// aliases are the misheard forms.
    static func terms(from rulesText: String) -> [CustomVocabularyTerm] {
        var aliases: [String: [String]] = [:]
        var order: [String] = []
        for (from, to) in DictationFormatter.rules(from: rulesText) {
            if aliases[to] == nil { order.append(to); aliases[to] = [] }
            if from.caseInsensitiveCompare(to) != .orderedSame { aliases[to]!.append(from) }
        }
        return order.map { CustomVocabularyTerm(text: $0, aliases: aliases[$0]!.isEmpty ? nil : aliases[$0]) }
    }

    /// Whole-word, case-insensitive replacement in every segment.
    static func apply(_ pairs: [(String, String)], to segments: [TranscriptSegment]) -> [TranscriptSegment] {
        guard !pairs.isEmpty else { return segments }
        let regexes = pairs.compactMap { from, to in
            (try? NSRegularExpression(pattern: "(?i)(?<![\\p{L}\\p{N}])\(NSRegularExpression.escapedPattern(for: from))(?![\\p{L}\\p{N}])"))
                .map { ($0, NSRegularExpression.escapedTemplate(for: to)) }
        }
        return segments.map { seg in
            var s = seg
            for (re, tpl) in regexes {
                s.text = re.stringByReplacingMatches(in: s.text, range: NSRange(s.text.startIndex..., in: s.text), withTemplate: tpl)
            }
            return s
        }
    }

    public static func selfCheck() {
        let t = terms(from: "# names\ncyber g -> Synergia\nsinergy -> Synergia\nViktor")
        precondition(t.map(\.text) == ["Synergia", "Viktor"], "vocab: terms grouped by target")
        precondition(t[0].aliases == ["cyber g", "sinergy"] && t[1].aliases == nil, "vocab: aliases")
        let seg = TranscriptSegment(offsetSeconds: 0, endSeconds: 1, speaker: "You", text: "Sinergy and sinergyX, Sinergy.")
        precondition(apply([("sinergy", "Synergia")], to: [seg])[0].text == "Synergia and sinergyX, Synergia.", "vocab: whole-word apply")
    }
}
