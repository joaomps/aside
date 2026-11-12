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
    private let queue = DispatchQueue(label: "aside.systemtap", qos: .userInitiated)

    // Recap path lives entirely OFF the IO thread: the callback only memcpy's raw bytes
    // into this preallocated ring; a drain timer reconstructs buffers + invokes onPCM.
    private let recapRing = RawAudioRing(capacityBytes: 4 * 1024 * 1024) // ~20 s @ 48k/2ch/16-bit
    private var recapTimer: DispatchSourceTimer?
    private var recapEnabled = false
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var rateListener: AudioObjectPropertyListenerBlock?

    // Device-switch resilience: each output-device / clock-rate change closes the current
    // file and starts a new segment; stop() stitches them back into one aligned track.
    private var outputURL: URL?
    private var segments: [TrackStitcher.Segment] = []
    private var t0: TimeInterval = 0
    private var restartWork: DispatchWorkItem?
    private var restartAttempts = 0

    public private(set) var format: AVAudioFormat?

    /// Optional live consumer for the streaming recap (Stage 7). Invoked on the drain
    /// queue (NOT the realtime IO thread) with an owned buffer — safe to keep/forward.
    public var onPCM: ((AVAudioPCMBuffer) -> Void)?

    /// Per-app tap: bundle-id prefixes of the meeting app (Teams, a browser). Resolved to
    /// Core Audio process objects at every segment start; none found → global tap.
    public var bundlePrefixes: [String] = []

    public init() {}

    /// Begin capturing system audio to `outputURL` (a .caf — lossless, any channel layout).
    public func start(outputURL: URL) throws {
        self.outputURL = outputURL
        segments = []
        t0 = ProcessInfo.processInfo.systemUptime
        recapEnabled = onPCM != nil
        try beginSegment(url: outputURL)
        addOutputDeviceListener()
    }

    /// One tap + aggregate + file + IO proc, clocked off the CURRENT default output device.
    private func beginSegment(url outputURL: URL) throws {
        // 1. Global tap: capture everything, exclude our own process (we play no audio,
        //    but excluding self is the safe, feedback-proof choice).
        let procs = bundlePrefixes.isEmpty ? [] : MeetingDetector.processObjects(matching: bundlePrefixes)
        let tapDesc = procs.isEmpty ? CATapDescription(stereoGlobalTapButExcludeProcesses: [])
                                    : CATapDescription(stereoMixdownOfProcesses: procs)
        DebugLog.log("tap: \(procs.isEmpty ? "global" : "per-app \(bundlePrefixes) (\(procs.count) process(es))")")
        tapDesc.uuid = UUID()
        tapDesc.muteBehavior = .unmuted // do NOT mute the user's speakers while tapping

        var tap = AudioObjectID.unknown
        var err = AudioHardwareCreateProcessTap(tapDesc, &tap)
        guard err == noErr, tap.isValid else {
            throw AsideError("AudioHardwareCreateProcessTap failed: \(err) (system-audio permission?)")
        }
        tapID = tap

        // 2. Read the tap's native stream format (typically 48 kHz Float32 stereo).
        var asbd = try tap.readAudioTapStreamBasicDescription()

        // 3. Private aggregate device clocked off the current default output device.
        let outputUID = try AudioObjectID.readDefaultSystemOutputDevice().readDeviceUID()
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Aside-SystemTap",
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
            throw AsideError("AudioHardwareCreateAggregateDevice failed: \(err)")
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
            throw AsideError("could not build AVAudioFormat from tap ASBD")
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
        guard err == noErr, let proc else { throw AsideError("AudioDeviceCreateIOProcIDWithBlock failed: \(err)") }
        procID = proc

        err = AudioDeviceStart(aggregateID, proc)
        guard err == noErr else { throw AsideError("AudioDeviceStart failed: \(err)") }

        if recapEnabled { startRecapDrain() }
        addRateListener()
        segments.append(TrackStitcher.Segment(url: outputURL,
                                              startOffset: ProcessInfo.processInfo.systemUptime - t0))
        DebugLog.log("tap: started \(fmt.sampleRate)Hz ch=\(fmt.channelCount) -> \(outputURL.lastPathComponent)")
    }

    /// Tear down the current segment's IO (tap, aggregate, file). Listeners on the system
    /// object stay; the per-aggregate rate listener goes with the aggregate.
    private func endSegment() {
        recapTimer?.cancel()
        recapTimer = nil
        removeRateListener()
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
        _ = recapRing.drain() // leftover bytes are in the old format
    }

    /// Debounced: AirPods connecting fires several property changes in a burst.
    private func scheduleRestart(_ reason: String, after delay: TimeInterval = 0.5) {
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.restartSegment(reason) }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func restartSegment(_ reason: String) {
        guard let base = outputURL else { return } // stopped meanwhile
        endSegment()
        let url = TrackStitcher.segmentURL(base: base, index: segments.count + 1)
        do {
            try beginSegment(url: url)
            restartAttempts = 0
            DebugLog.log("tap: restarted after \(reason) -> segment \(segments.count)")
        } catch {
            restartAttempts += 1
            DebugLog.log("tap: restart FAILED (\(reason), attempt \(restartAttempts)): \(error)")
            if restartAttempts < 6 { scheduleRestart(reason, after: 1.0) }
        }
    }

    /// Drains the ring off the RT thread, rebuilds an owned PCM buffer, feeds the recap.
    private func startRecapDrain() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "aside.recapdrain", qos: .utility))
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
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            DebugLog.log("tap: default system output device CHANGED mid-recording")
            self?.scheduleRestart("output device change")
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

    /// The aggregate's clock can flip under us (A2DP 48 kHz → HFP 24 kHz when a call
    /// grabs the AirPods mic) without a device change; the open file would then be at the
    /// wrong rate, so start a new segment.
    private func addRateListener() {
        guard aggregateID.isValid else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let agg = aggregateID
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, let rate = try? agg.readNominalSampleRate(),
                  rate > 0, rate != self.format?.sampleRate else { return }
            DebugLog.log("tap: aggregate clock CHANGED to \(rate)Hz mid-recording")
            self.scheduleRestart("clock change")
        }
        rateListener = block
        AudioObjectAddPropertyListenerBlock(agg, &addr, DispatchQueue.main, block)
    }

    private func removeRateListener() {
        guard let block = rateListener, aggregateID.isValid else { rateListener = nil; return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(aggregateID, &addr, DispatchQueue.main, block)
        rateListener = nil
    }

    public func stop() {
        restartWork?.cancel()
        restartWork = nil
        recapEnabled = false
        removeOutputDeviceListener()
        endSegment()
        if let outputURL { TrackStitcher.finalize(segments, into: outputURL) }
        outputURL = nil
        segments = []
        DebugLog.log("tap: stopped")
    }

    deinit { stop() }
}
