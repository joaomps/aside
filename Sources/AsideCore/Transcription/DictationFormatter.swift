import Foundation

/// Post-ASR cleanup for dictation (the Wispr Flow "polish" step, minus the LLM):
/// strip filler words, tidy whitespace/punctuation, apply the user's personal
/// dictionary, capitalize the first letter. Pure logic — covered by selfCheck().
public enum DictationFormatter {
    /// `rules` is the raw Preferences text: one rule per line, either
    /// "misheard -> Replacement" or a bare word whose casing is forced (e.g. "SaaS").
    public static func format(_ raw: String, rules rulesText: String = "") -> String {
        var t = fillerRegex.stringByReplacingMatches(
            in: raw, range: NSRange(raw.startIndex..., in: raw), withTemplate: "")
        t = t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: " ([,.;:!?])", with: "$1", options: .regularExpression)

        for (from, to) in rules(from: rulesText) {
            let pattern = "(?i)\\b" + NSRegularExpression.escapedPattern(for: from) + "\\b"
            let template = to.replacingOccurrences(of: "\\", with: "\\\\")
                             .replacingOccurrences(of: "$", with: "\\$")
            t = t.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }

        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        while let f = t.first, " ,.;:!?".contains(f) { t.removeFirst() } // orphaned by filler removal
        if let f = t.first, f.isLowercase { t = f.uppercased() + t.dropFirst() }
        return t
    }

    static func rules(from text: String) -> [(String, String)] {
        text.replacingOccurrences(of: "→", with: "->")
            .split(separator: "\n")
            .compactMap { line in
                let parts = line.components(separatedBy: "->")
                let from = parts[0].trimmingCharacters(in: .whitespaces)
                guard !from.isEmpty, !from.hasPrefix("#") else { return nil }
                let to = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : from
                return to.isEmpty ? nil : (from, to)
            }
    }

    // Standalone filler + its trailing punctuation; lookarounds keep "umbrella"/"circum" intact.
    private static let fillerRegex = try! NSRegularExpression(
        pattern: "(?i)(?<![\\p{L}'])(?:um+|uh+|uhm|erm|hmm+|mhm)(?![\\p{L}']) ?[,.!?]?")

    public static func selfCheck() {
        precondition(format("um, hello world") == "Hello world")
        precondition(format("hello, um, world") == "Hello, world")
        precondition(format("send it to jon", rules: "jon -> John") == "Send it to John")
        precondition(format("i use saas daily", rules: "saas -> SaaS") == "I use SaaS daily")
        precondition(format("meet viktor", rules: "Viktor") == "Meet Viktor")
        precondition(format("  uh   ") == "")
        precondition(format("the umbrella , yes") == "The umbrella, yes")
        precondition(rules(from: "# comment\na -> b\nc").count == 2)
    }
}
