import AudioToolbox
import AVFoundation
import CoreAudio

/// Captures **system audio output** (everything playing through the speakers — the far
/// side of any Zoom/Teams/Meet call) via a Core Audio process tap + private aggregate
/// device. No screen-recording permission, no ScreenCaptureKit. Writes the tap's native
/// PCM straight to a file (AudioCap's proven pattern); resample-to-16k happens later at
/// transcribe time. The IO swap point if we ever need the ScreenCaptureKit fallback.
@available(macOS 14.2, *)
public final class ProcessTapCapturer {
    private var tapID = AudioObjectID.unknown
    private var aggregateID = AudioObjectID.unknown
    private var procID: AudioDeviceIOProcID?
    private var file: AVAudioFile?
    private let queue = DispatchQueue(label: "trace.systemtap", qos: .userInitiated)

    // Recap path lives entirely OFF the IO thread: the callback only memcpy's raw bytes
    // into this preallocated ring; a drain timer reconstructs buffers + invokes onPCM.
    private let recapRing = RawAudioRing(capacityBytes: 4 * 1024 * 1024) // ~20 s @ 48k/2ch/16-bit
    private var recapTimer: DispatchSourceTimer?
    private var recapEnabled = false
    private var deviceListener: AudioObjectPropertyListenerBlock?

    public private(set) var format: AVAudioFormat?

    /// Optional live consumer for the streaming recap (Stage 7). Invoked on the drain
    /// queue (NOT the realtime IO thread) with an owned buffer — safe to keep/forward.
    public var onPCM: ((AVAudioPCMBuffer) -> Void)?

    public init() {}

    /// Begin capturing system audio to `outputURL` (a .caf — lossless, any channel layout).
    public func start(outputURL: URL) throws {
        // 1. Global tap: capture everything, exclude our own process (we play no audio,
        //    but excluding self is the safe, feedback-proof choice).
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tapDesc.uuid = UUID()
        tapDesc.muteBehavior = .unmuted // do NOT mute the user's speakers while tapping

        var tap = AudioObjectID.unknown
        var err = AudioHardwareCreateProcessTap(tapDesc, &tap)
        guard err == noErr, tap.isValid else {
            throw TraceError("AudioHardwareCreateProcessTap failed: \(err) (system-audio permission?)")
        }
        tapID = tap

        // 2. Read the tap's native stream format (typically 48 kHz Float32 stereo).
        var asbd = try tap.readAudioTapStreamBasicDescription()

        // 3. Private aggregate device clocked off the current default output device.
        let outputUID = try AudioObjectID.readDefaultSystemOutputDevice().readDeviceUID()
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "TraceClone-SystemTap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,   // never shows in the Sound menu
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: tapDesc.uuid.uuidString,
            ]],
        ]
        var aggregate = AudioObjectID.unknown
        err = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregate)
        guard err == noErr, aggregate.isValid else {
            throw TraceError("AudioHardwareCreateAggregateDevice failed: \(err)")
        }
        aggregateID = aggregate

        // The aggregate is clocked by the output device, and IO callbacks arrive at THAT
        // rate — not necessarily the tap ASBD's. Bluetooth HFP (AirPods with the mic in
        // use, i.e. every meeting) clocks at 24 kHz while the ASBD still says 48 kHz;
        // writing the file at the ASBD rate then plays back at 2× (the chipmunk bug).
        // The clock wins.
        if let clockRate = try? aggregate.readNominalSampleRate(), clockRate > 0,
           clockRate != asbd.mSampleRate {
            DebugLog.log("tap: aggregate clock \(clockRate)Hz != tap format \(asbd.mSampleRate)Hz — using clock rate")
            asbd.mSampleRate = clockRate
        }
        guard let fmt = AVAudioFormat(streamDescription: &asbd) else {
            throw TraceError("could not build AVAudioFormat from tap ASBD")
        }
        format = fmt

        // 4. Output file in the tap's native format (at the aggregate's clock rate).
        let settings: [String: Any] = [
            AVFormatIDKey: asbd.mFormatID,
            AVSampleRateKey: fmt.sampleRate,
            AVNumberOfChannelsKey: fmt.channelCount,
        ]
        file = try AVAudioFile(forWriting: outputURL, settings: settings,
                               commonFormat: .pcmFormatFloat32, interleaved: fmt.isInterleaved)

        // 5. IO proc. Realtime thread: only the proven file write + a raw memcpy into the
        //    ring. NO allocation here (allocating in the RT callback stalls the proc on long
        //    recordings — the cause of the half-meeting truncation).
        recapEnabled = onPCM != nil
        var proc: AudioDeviceIOProcID?
        err = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, queue) { [weak self] _, inInputData, _, _, _ in
            guard let self, let file = self.file, let fmt = self.format else { return }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: fmt, bufferListNoCopy: inInputData, deallocator: nil) else { return }
            try? file.write(from: buffer)
            if self.recapEnabled {
                let mb = inInputData.pointee.mBuffers // interleaved tap ⇒ single buffer
                if let data = mb.mData { self.recapRing.write(data, Int(mb.mDataByteSize)) }
            }
        }
        guard err == noErr, let proc else { throw TraceError("AudioDeviceCreateIOProcIDWithBlock failed: \(err)") }
        procID = proc

        err = AudioDeviceStart(aggregateID, proc)
        guard err == noErr else { throw TraceError("AudioDeviceStart failed: \(err)") }

        if recapEnabled { startRecapDrain() }
        addOutputDeviceListener() // logs if a device change coincides with the tap dying

        DebugLog.log("tap: started \(fmt.sampleRate)Hz ch=\(fmt.channelCount) -> \(outputURL.lastPathComponent)")
    }

    /// Drains the ring off the RT thread, rebuilds an owned PCM buffer, feeds the recap.
    private func startRecapDrain() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "trace.recapdrain", qos: .utility))
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler { [weak self] in
            guard let self, let cb = self.onPCM, let fmt = self.format,
                  let bytes = self.recapRing.drain() else { return }
            let bpf = Int(fmt.streamDescription.pointee.mBytesPerFrame)
            guard bpf > 0 else { return }
            let frames = bytes.count / bpf
            guard frames > 0,
                  let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames)) else { return }
            buf.frameLength = AVAudioFrameCount(frames)
            bytes.withUnsafeBytes { src in
                if let d = buf.audioBufferList.pointee.mBuffers.mData, let s = src.baseAddress {
                    memcpy(d, s, frames * bpf)
                }
            }
            cb(buf)
        }
        timer.resume()
        recapTimer = timer
    }

    private func addOutputDeviceListener() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            DebugLog.log("tap: default system output device CHANGED mid-recording (can stop the tap)")
        }
        deviceListener = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID.system, &addr, DispatchQueue.main, block)
    }

    private func removeOutputDeviceListener() {
        guard let block = deviceListener else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(AudioObjectID.system, &addr, DispatchQueue.main, block)
        deviceListener = nil
    }

    public func stop() {
        recapTimer?.cancel()
        recapTimer = nil
        recapEnabled = false
        removeOutputDeviceListener()
        if aggregateID.isValid {
            AudioDeviceStop(aggregateID, procID)
            if let procID { AudioDeviceDestroyIOProcID(aggregateID, procID) }
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = .unknown
        }
        if tapID.isValid {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = .unknown
        }
        procID = nil
        file = nil
        DebugLog.log("tap: stopped")
    }

    deinit { stop() }
}
