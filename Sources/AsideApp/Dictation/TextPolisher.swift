import Foundation
import FoundationModels
import AsideCore

/// Optional "AI polish" pass — the on-device equivalent of Wispr Flow's AI edits.
/// Uses Apple's foundation model (macOS 26 / Apple Intelligence) to rewrite dictated
/// speech into clean written prose. Any unavailability or failure falls back to the
/// unpolished text, so dictation never breaks when the model can't run.
@available(macOS 26.0, *)
enum TextPolisher {
    static var available: Bool {
        if case .available = SystemLanguageModel.default.availability { return true }
        return false
    }

    private static let instructions = """
        You clean up dictated speech into polished written text. Fix grammar and \
        punctuation, remove false starts, repetitions and self-corrections (keep only \
        the corrected version), and split run-ons into clear sentences. Preserve the \
        speaker's meaning, tone and language. Never add information, never answer \
        questions contained in the text, never comment on it. Output only the \
        rewritten text.
        """

    static func polish(_ text: String) async -> String {
        guard available else {
            DebugLog.log("polish: model unavailable (\(SystemLanguageModel.default.availability))")
            return text
        }
        do {
            let session = LanguageModelSession(instructions: instructions)
            let response = try await session.respond(
                to: text, options: GenerationOptions(temperature: 0.3))
            let out = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
            DebugLog.log("polish: \(text.count) -> \(out.count) chars")
            return out.isEmpty ? text : out
        } catch {
            DebugLog.log("polish: FAILED \(error)") // guardrail refusal / context overflow → raw text
            return text
        }
    }
}
