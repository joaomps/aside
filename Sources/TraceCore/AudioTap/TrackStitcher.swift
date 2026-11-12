import AVFoundation

/// Joins the per-device segments a capturer writes when the audio device changes
/// mid-recording (AirPods connect/disconnect, Bluetooth A2DP→HFP rate flip) back into
/// one track. Gaps between segments become silence, keyed off each segment's start
/// offset, so mic and system tracks stay aligned to the same wall clock.
public enum TrackStitcher {
    public struct Segment: Sendable {
        public let url: URL
        /// Seconds since the capture started when this segment began.
        public let startOffset: TimeInterval
        public init(url: URL, startOffset: TimeInterval) {
            self.url = url
            self.startOffset = startOffset
        }
    }

    /// File URL for segment `index` (1-based; segment 1 is `base` itself).
    public static func segmentURL(base: URL, index: Int) -> URL {
        index <= 1 ? base : base.deletingPathExtension().appendingPathExtension("part\(index).caf")
    }

    /// Replace `output` (= segment 1) with all segments stitched together. No-op for a
    /// single segment. On failure the part files are kept so no audio is lost.
    public static func finalize(_ segments: [Segment], into output: URL) {
        guard segments.count > 1 else { return }
        let tmp = output.deletingPathExtension().appendingPathExtension("stitched.caf")
        let fm = FileManager.default
        do {
            try? fm.removeItem(at: tmp)
            try stitch(segments, into: tmp)
            try fm.removeItem(at: output)
            try fm.moveItem(at: tmp, to: output)
            for s in segments.dropFirst() { try? fm.removeItem(at: s.url) }
            DebugLog.log("stitch: \(segments.count) segments -> \(output.lastPathComponent)")
        } catch {
            DebugLog.log("stitch: FAILED \(error) — part files kept next to \(output.lastPathComponent)")
        }
    }

    /// Concatenate `segments` into `output`, in the first segment's rate/channel count.
    public static func stitch(_ segments: [Segment], into output: URL) throws {
        guard let first = segments.first else { return }
        let firstFmt = try AVAudioFile(forReading: first.url).processingFormat
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: firstFmt.sampleRate,
                                         channels: firstFmt.channelCount,
                                         interleaved: false) else {
            throw TraceError("stitch: bad target format")
        }
        let out = try AVAudioFile(forWriting: output, settings: target.settings,
                                  commonFormat: .pcmFormatFloat32, interleaved: false)
        var written: AVAudioFramePosition = 0
        for seg in segments {
            let expected = AVAudioFramePosition(seg.startOffset * target.sampleRate)
            if expected > written {
                try writeSilence(frames: expected - written, to: out, format: target)
                written = expected
            }
            written += try append(seg.url, to: out, format: target)
        }
    }

    private static func writeSilence(frames: AVAudioFramePosition, to out: AVAudioFile,
                                     format: AVAudioFormat) throws {
        let chunk: AVAudioFrameCount = 16384
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return }
        var left = frames
        while left > 0 {
            let n = AVAudioFrameCount(min(AVAudioFramePosition(chunk), left))
            buf.frameLength = n // fresh buffers are zero-filled
            try out.write(from: buf)
            left -= AVAudioFramePosition(n)
        }
    }

    /// Append one file, converting rate/channels as needed. Returns frames written.
    private static func append(_ url: URL, to out: AVAudioFile,
                               format target: AVAudioFormat) throws -> AVAudioFramePosition {
        let inFile = try AVAudioFile(forReading: url)
        let inFmt = inFile.processingFormat
        guard let conv = AVAudioConverter(from: inFmt, to: target) else {
            throw TraceError("stitch: no converter \(inFmt) -> \(target)")
        }
        let inCap: AVAudioFrameCount = 8192
        let outCap = AVAudioFrameCount(Double(inCap) * target.sampleRate / inFmt.sampleRate) + 1024
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: inCap) else { return 0 }
        var total: AVAudioFramePosition = 0
        var eof = false
        while true {
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: outCap) else { break }
            var convError: NSError?
            let status = conv.convert(to: outBuf, error: &convError) { _, outStatus in
                if eof { outStatus.pointee = .endOfStream; return nil }
                do { try inFile.read(into: inBuf, frameCount: inCap) } catch { inBuf.frameLength = 0 }
                if inBuf.frameLength == 0 {
                    eof = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                outStatus.pointee = .haveData
                return inBuf
            }
            if let convError { throw convError }
            if outBuf.frameLength > 0 {
                try out.write(from: outBuf)
                total += AVAudioFramePosition(outBuf.frameLength)
            }
            if status == .endOfStream || status == .error { break }
        }
        return total
    }

    /// Two synthetic segments at different rates with a 0.5 s gap → 2.5 s @ 48 kHz.
    public static func selfCheck() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stitch-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func tone(_ name: String, rate: Double, seconds: Double) throws -> URL {
            let url = dir.appendingPathComponent(name)
            let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
            let file = try AVAudioFile(forWriting: url, settings: fmt.settings)
            let n = AVAudioFrameCount(rate * seconds)
            let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n)!
            buf.frameLength = n
            for i in 0..<Int(n) { buf.floatChannelData![0][i] = sinf(Float(i) * 0.05) * 0.3 }
            try file.write(from: buf)
            return url
        }
        let a = try tone("a.caf", rate: 48_000, seconds: 1)
        let b = try tone("b.caf", rate: 24_000, seconds: 1)
        let out = dir.appendingPathComponent("out.caf")
        try stitch([Segment(url: a, startOffset: 0), Segment(url: b, startOffset: 1.5)], into: out)
        let result = try AVAudioFile(forReading: out)
        let frames = result.length
        precondition(result.processingFormat.sampleRate == 48_000, "stitch: wrong rate")
        precondition(abs(frames - 120_000) < 1_200, "stitch: expected ~120000 frames, got \(frames)")
    }
}
