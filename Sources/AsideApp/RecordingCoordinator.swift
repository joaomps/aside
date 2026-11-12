import AppKit
import Foundation
import AsideCore

/// Session lifecycle spine: owns t0, starts both capturers into the session folder,
/// records key-moment offsets, and on stop runs the on-device pipeline → transcript.md.
@MainActor
final class RecordingCoordinator: ObservableObject {
    enum State: Equatable { case idle, recording, processing }

    @Published private(set) var state: State = .idle
    @Published private(set) var recapText = ""        // live recap (Stage 7)
    @Published private(set) var processingStatus = "" // download/transcribe status shown on the bar

    var onStateChange: (() -> Void)?

    private let store = SessionStore()
    private let calendar = CalendarContext()
    private var systemTap: ProcessTapCapturer?
    private var mic: MicCapturer?
    private var liveRecap: LiveRecap?
    private var session: Session?
    private var folder: URL?
    private var startTime: Date?
    private var keyMoments: [KeyMoment] = []

    var isRecording: Bool { state == .recording }
    var elapsed: TimeInterval { startTime.map { Date().timeIntervalSince($0) } ?? 0 }

    func toggle() { isRecording ? stop() : start() }

    /// Calendar prompt once (no-op when already decided); titles need it from the first meeting.
    func requestCalendarAccess() {
        guard !calendar.hasAccess else { return }
        Task { _ = await calendar.requestAccess() }
    }

    /// `meeting`: started from the auto-detect prompt → tap only that app's audio.
    func start(meeting: DetectedMeeting? = nil) {
        guard state == .idle else { return }
        var s = Session(title: meeting?.app ?? "Session", startedAt: Date())
        if let event = calendar.currentEvent(), !event.title.isEmpty {
            s.title = event.title
            s.attendees = event.attendees
        }
        do {
            let dir = try store.createFolder(for: s)
            let sysCap = ProcessTapCapturer()
            sysCap.bundlePrefixes = meeting?.bundlePrefixes ?? []
            let micCap = MicCapturer()
            try sysCap.start(outputURL: dir.appendingPathComponent(s.systemTrackName))
            try micCap.start(outputURL: dir.appendingPathComponent(s.micTrackName))

            // Live recap: stream the system track to a low-latency ASR. The onPCM closure
            // captures only the Sendable queue, so the IO callback stays off the main actor.
            recapText = ""
            let recap = LiveRecap()
            recap.onText = { [weak self] text in self?.recapText = text }
            recap.start()
            let recapQueue = recap.queue
            sysCap.onPCM = { buffer in recapQueue.enqueue(buffer) }
            liveRecap = recap

            systemTap = sysCap
            mic = micCap
            session = s
            folder = dir
            startTime = Date()
            keyMoments = []
            setState(.recording)
            DebugLog.log("coordinator: started \(s.title)")
        } catch {
            DebugLog.log("coordinator: start FAILED \(error)")
            systemTap?.stop(); mic?.stop()
            systemTap = nil; mic = nil
        }
    }

    func addKeyMoment(_ text: String) {
        guard state == .recording, let startTime else { return }
        let km = KeyMoment(offsetSeconds: Date().timeIntervalSince(startTime), text: text)
        keyMoments.append(km)
        DebugLog.log("keymoment: \(TranscriptMerger.timecode(km.offsetSeconds)) \(text)")
    }

    func stop() {
        guard state == .recording, var s = session, let dir = folder else { return }
        systemTap?.onPCM = nil
        systemTap?.stop(); mic?.stop()
        let recapCleanup = liveRecap?.stop(); liveRecap = nil
        recapText = ""
        systemTap = nil; mic = nil
        s.endedAt = Date()
        s.keyMoments = keyMoments
        setState(.processing)

        let micURL = dir.appendingPathComponent(s.micTrackName)
        let sysURL = dir.appendingPathComponent(s.systemTrackName)
        // Honor the engine preference (default: Fast / Parakeet multilingual v3).
        let engineKey = SpeechEngines.key()
        let useWhisper = engineKey == "best"
        let asr = SpeechEngines.make(engineKey)
        let diar = DiarizationEngine()
        let pipeline = TranscriptionPipeline(asr: asr, diarizer: diar, library: SpeakerLibrary())
        let store = self.store
        let kms = keyMoments
        processingStatus = useWhisper ? "Downloading Whisper model (first run, ~1 GB)…" : "Preparing models…"
        Task { @MainActor in
            await recapCleanup?.value // free the streaming model before the batch one loads
            do {
                // Surface the first-run download instead of a silent hang (Parakeet reports a
                // fraction; WhisperKit downloads without one, so the prepared message stands).
                try await asr.ensureLoaded { frac in
                    Task { @MainActor [weak self] in
                        self?.processingStatus = "Downloading speech model… \(Int(frac * 100))%"
                    }
                }
                self.processingStatus = "Preparing speaker model…"
                try await diar.ensureLoaded()
                self.processingStatus = "Transcribing…"
                let out = try await pipeline.run(title: s.title, startedAt: s.startedAt,
                                                 micURL: micURL, systemURL: sysURL, keyMoments: kms)
                s.speakers = out.speakers
                try store.writeTranscript(out.markdown, for: s)
                try store.save(s)
                try? store.saveVoices(out.voices, for: s)
                DebugLog.log("coordinator: transcript written for \(s.title)")
                let done = s
                Task { await MeetingNotes.run(done, folder: dir) } // off the bar: LLM can take a minute
            } catch {
                DebugLog.log("coordinator: pipeline FAILED \(error)")
                try? store.save(s) // keep audio + meta even if transcription failed
            }
            self.processingStatus = ""
            self.session = nil; self.folder = nil; self.startTime = nil
            self.setState(.idle)
        }
    }

    private func setState(_ s: State) {
        state = s
        onStateChange?()
    }

}
