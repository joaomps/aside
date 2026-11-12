import AppKit
import AsideCore

/// The Wispr Flow loop: hold a key anywhere → speak → release → polished text lands at
/// the cursor of the frontmost app. Quick-tap = hands-free (tap again to finish).
/// Owns its own MicCapturer + temp file; reuses the meeting engines via SpeechTranscriber.
@MainActor
final class DictationController {
    enum State: Equatable { case idle, listening(handsFree: Bool), transcribing }

    private(set) var state: State = .idle { didSet { onStateChange?(state) } }

    var onStateChange: ((State) -> Void)?
    var onLevel: ((Float) -> Void)?    // mic RMS for the HUD waveform
    var onStatus: ((String) -> Void)?  // transcribing / model-download text
    var onFlash: ((String) -> Void)?   // brief result toast

    let history = DictationHistory()

    private let mic = MicCapturer()
    private let audioURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("tc-dictation.caf")
    private var startedAt: Date?
    private var downAt: Date?
    private var ignoreNextUp = false
    private var engines: [String: any SpeechTranscriber] = [:]

    // MARK: Fn key — hold = push-to-talk, tap (<0.35 s) = hands-free toggle

    func fnDown() {
        if case .listening(true) = state { ignoreNextUp = true; finish(); return }
        guard state == .idle else { return }
        downAt = Date()
        begin()
    }

    func fnUp() {
        if ignoreNextUp { ignoreNextUp = false; return }
        guard case .listening(false) = state else { return }
        if let d = downAt, Date().timeIntervalSince(d) < 0.35 {
            state = .listening(handsFree: true) // tap: lock on; next tap finishes
        } else {
            finish()
        }
    }

    // MARK: recordable shortcut — plain push-to-talk

    func holdDown() {
        if case .listening(true) = state { finish(); return }
        guard state == .idle else { return }
        downAt = .distantPast // never counts as a tap
        begin()
    }

    func holdUp() {
        guard case .listening(false) = state else { return }
        finish()
    }

    /// Warm the current engine so first dictation doesn't stall on model load.
    func preload() {
        let asr = currentEngine()
        Task.detached(priority: .utility) { try? await asr.ensureLoaded(progress: nil) }
    }

    // MARK: lifecycle

    private func begin() {
        try? FileManager.default.removeItem(at: audioURL)
        mic.onLevel = { [weak self] level in
            Task { @MainActor in self?.onLevel?(level) }
        }
        do {
            try mic.start(outputURL: audioURL)
            startedAt = Date()
            state = .listening(handsFree: false)
            playSound("Pop")
            DebugLog.log("dictation: listening")
        } catch {
            DebugLog.log("dictation: mic start FAILED \(error)")
            state = .idle
        }
    }

    private func finish() {
        guard case .listening = state else { return }
        mic.stop()
        playSound("Tink")
        let duration = startedAt.map { Date().timeIntervalSince($0) } ?? 0
        startedAt = nil
        guard duration >= 0.4 else { state = .idle; return } // accidental press
        state = .transcribing
        onStatus?("Transcribing…")
        let asr = currentEngine()
        Task { @MainActor in
            do {
                try await asr.ensureLoaded { frac in
                    Task { @MainActor [weak self] in
                        self?.onStatus?("Downloading speech model… \(Int(frac * 100))%")
                    }
                }
                let segments = try await asr.transcribe(fileURL: audioURL, defaultSpeaker: "You")
                let raw = segments.map(\.text).joined(separator: " ")
                let rules = UserDefaults.standard.string(forKey: "aside.dictionary") ?? ""
                var text = DictationFormatter.format(raw, rules: rules)
                if !text.isEmpty, UserDefaults.standard.bool(forKey: "aside.aiPolish"),
                   #available(macOS 26.0, *) {
                    onStatus?("Polishing…")
                    text = await TextPolisher.polish(text)
                }
                if text.isEmpty {
                    onFlash?("Didn't catch that")
                } else if TextInserter.insert(text) {
                    history.add(text: text,
                                app: NSWorkspace.shared.frontmostApplication?.localizedName)
                    onFlash?("✓ Inserted")
                    DebugLog.log("dictation: inserted \(text.count) chars")
                } else {
                    history.add(text: text, app: nil)
                    onFlash?("Copied — grant Accessibility to auto-insert")
                    DebugLog.log("dictation: copied only (no Accessibility)")
                }
            } catch {
                DebugLog.log("dictation: transcribe FAILED \(error)")
                onFlash?("Transcription failed")
            }
            state = .idle
        }
    }

    /// Same engine prefs as the meeting transcript (aside.transcriptEngine / aside.modelVersion),
    /// cached so repeated dictations don't reload models.
    private func currentEngine() -> any SpeechTranscriber {
        let d = UserDefaults.standard
        let key = d.string(forKey: "aside.transcriptEngine") == "best" ? "best"
                : d.string(forKey: "aside.modelVersion") == "v2" ? "fast-v2" : "fast-v3"
        if let e = engines[key] { return e }
        let e: any SpeechTranscriber = key == "best"
            ? WhisperEngine()
            : ASREngine(englishOnly: key == "fast-v2")
        engines[key] = e
        return e
    }

    private func playSound(_ name: String) {
        guard UserDefaults.standard.object(forKey: "aside.dictationSounds") as? Bool ?? true else { return }
        NSSound(named: name)?.play()
    }
}
