import AVFoundation

/// Captures the **microphone** via AVAudioEngine's input node, independent of the system
/// tap. Writes native-format PCM to a .caf. Separate graph ⇒ separate clock; the two
/// tracks are reconciled by a common start time (host-time stamping is the Stage 8 upgrade).
///
/// Device-switch resilience: AVAudioEngine stops itself on a configuration change (AirPods
/// connect/disconnect, input format change). We then start a fresh engine — which binds to
/// the current default input — into a new segment file; stop() stitches the segments.
public final class MicCapturer {
    private var engine = AVAudioEngine()
    private var file: AVAudioFile?
    private var outputURL: URL?
    private var segments: [TrackStitcher.Segment] = []
    private var t0: TimeInterval = 0
    private var configObserver: NSObjectProtocol?
    private var restartWork: DispatchWorkItem?
    private var restartAttempts = 0

    public private(set) var format: AVAudioFormat?

    /// Optional per-buffer RMS (channel 0) for level meters; called on the audio thread.
    public var onLevel: (@Sendable (Float) -> Void)?

    public init() {}

    public func start(outputURL: URL) throws {
        self.outputURL = outputURL
        segments = []
        t0 = ProcessInfo.processInfo.systemUptime
        try beginSegment(url: outputURL)
    }

    private func beginSegment(url: URL) throws {
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0) // hardware input format (e.g. 48 kHz mono)
        guard fmt.sampleRate > 0 else { throw AsideError("microphone unavailable (0 Hz) — permission?") }
        format = fmt

        file = try AVAudioFile(forWriting: url, settings: fmt.settings,
                               commonFormat: .pcmFormatFloat32, interleaved: false)

        input.installTap(onBus: 0, bufferSize: 4096, format: fmt) { [weak self] buffer, _ in
            try? self?.file?.write(from: buffer)
            if let onLevel = self?.onLevel, let ch = buffer.floatChannelData?[0] {
                let n = Int(buffer.frameLength)
                var sum: Float = 0
                for i in 0..<n { sum += ch[i] * ch[i] }
                onLevel(n > 0 ? sqrt(sum / Float(n)) : 0)
            }
        }
        engine.prepare()
        try engine.start()
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            DebugLog.log("mic: engine configuration CHANGED mid-recording")
            self?.scheduleRestart()
        }
        segments.append(TrackStitcher.Segment(url: url,
                                              startOffset: ProcessInfo.processInfo.systemUptime - t0))
        DebugLog.log("mic: started \(fmt.sampleRate)Hz ch=\(fmt.channelCount) -> \(url.lastPathComponent)")
    }

    private func endSegment() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning { engine.stop() }
        file = nil
    }

    /// Debounced; the new default input can take a moment to come up (0 Hz meanwhile).
    private func scheduleRestart(after delay: TimeInterval = 0.5) {
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.restartSegment() }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func restartSegment() {
        guard let base = outputURL else { return } // stopped meanwhile
        endSegment()
        engine = AVAudioEngine()
        let url = TrackStitcher.segmentURL(base: base, index: segments.count + 1)
        do {
            try beginSegment(url: url)
            restartAttempts = 0
        } catch {
            restartAttempts += 1
            DebugLog.log("mic: restart FAILED (attempt \(restartAttempts)): \(error)")
            if restartAttempts < 6 { scheduleRestart(after: 1.0) }
        }
    }

    public func stop() {
        restartWork?.cancel()
        restartWork = nil
        endSegment()
        if let outputURL { TrackStitcher.finalize(segments, into: outputURL) }
        outputURL = nil
        segments = []
        DebugLog.log("mic: stopped")
    }

    deinit { stop() }
}
