import AVFoundation

/// Captures the **microphone** via AVAudioEngine's input node, independent of the system
/// tap. Writes native-format PCM to a .caf. Separate graph ⇒ separate clock; the two
/// tracks are reconciled by a common start time (host-time stamping is the Stage 8 upgrade).
public final class MicCapturer {
    private let engine = AVAudioEngine()
    private var file: AVAudioFile?

    public private(set) var format: AVAudioFormat?

    /// Optional per-buffer RMS (channel 0) for level meters; called on the audio thread.
    public var onLevel: (@Sendable (Float) -> Void)?

    public init() {}

    public func start(outputURL: URL) throws {
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0) // hardware input format (e.g. 48 kHz mono)
        guard fmt.sampleRate > 0 else { throw TraceError("microphone unavailable (0 Hz) — permission?") }
        format = fmt

        file = try AVAudioFile(forWriting: outputURL, settings: fmt.settings,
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
        DebugLog.log("mic: started \(fmt.sampleRate)Hz ch=\(fmt.channelCount) -> \(outputURL.lastPathComponent)")
    }

    public func stop() {
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning { engine.stop() }
        file = nil
        DebugLog.log("mic: stopped")
    }

    deinit { stop() }
}
