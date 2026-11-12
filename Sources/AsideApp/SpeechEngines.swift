import Foundation
import AsideCore

/// Batch engine choice from prefs, shared by meetings and dictation.
/// `aside.transcriptEngine`: fast (Parakeet) | nemotron (multilingual) | best (Whisper).
enum SpeechEngines {
    static var language: String { UserDefaults.standard.string(forKey: "aside.language") ?? "auto" }

    /// Cache key: one entry per distinct engine configuration.
    static func key() -> String {
        let d = UserDefaults.standard
        switch d.string(forKey: "aside.transcriptEngine") {
        case "best": return "best"
        case "nemotron": return "nemotron-\(language)"
        default: return d.string(forKey: "aside.modelVersion") == "v2" ? "fast-v2" : "fast-v3"
        }
    }

    /// Dictionary terms boost Parakeet + Nemotron (Whisper has no CTC token timings).
    static let booster = VocabularyBooster { UserDefaults.standard.string(forKey: "aside.dictionary") ?? "" }

    static func make(_ key: String) -> any SpeechTranscriber {
        if key == "best" { return WhisperEngine() }
        if key.hasPrefix("nemotron-") {
            return NemotronEngine(language: String(key.dropFirst("nemotron-".count)), booster: booster)
        }
        return ASREngine(englishOnly: key == "fast-v2", booster: booster)
    }
}
