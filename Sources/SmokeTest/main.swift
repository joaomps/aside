import AVFoundation
import Foundation
import AsideCore

// Stage 1 verifier — no UI. Captures both tracks, then asserts each has real audio.
//   swift run SmokeTest record [seconds] [outdir]
// Pass condition: both system.caf and mic.caf have RMS above the silence floor.

func rms(_ url: URL) -> (rms: Float, seconds: Double)? {
    guard let f = try? AVAudioFile(forReading: url) else { return nil }
    let fmt = f.processingFormat
    let frames = AVAudioFrameCount(f.length)
    guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else { return nil }
    try? f.read(into: buf)
    guard let channels = buf.floatChannelData else { return nil }
    var sum = 0.0
    let n = Int(buf.frameLength)
    let ch = Int(fmt.channelCount)
    for c in 0..<ch { for i in 0..<n { let v = Double(channels[c][i]); sum += v * v } }
    let total = Double(n * ch)
    let r = total > 0 ? sqrt(sum / total) : 0
    return (Float(r), Double(f.length) / fmt.sampleRate)
}

let args = CommandLine.arguments
guard args.count >= 2, ["record", "check", "transcribe", "retranscribe", "voices", "translate", "summarize", "detect"].contains(args[1]) else {
    print("usage: SmokeTest <record [seconds] [outdir] | check | transcribe <audiofile> | retranscribe <sessionFolder> | voices <audio>... | translate <sessionFolder> <src> <dst> | summarize <sessionFolder> [model | --claude [model]] | detect>")
    exit(2)
}

// `retranscribe` — re-run the full pipeline (ASR both tracks + diarization + key moments)
// on an existing session folder, rewriting its transcript.md. Use after fixing audio.
if args[1] == "retranscribe" {
    guard args.count > 2 else { print("usage: SmokeTest retranscribe <sessionFolder> [--whisper]"); exit(2) }
    let dir = URL(fileURLWithPath: (args[2] as NSString).expandingTildeInPath, isDirectory: true)
    let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
    guard let data = try? Data(contentsOf: dir.appendingPathComponent("meta.json")),
          let session = try? dec.decode(Session.self, from: data) else {
        print("❌ no readable meta.json in \(dir.path)"); exit(1)
    }
    let useWhisper = args.contains("--whisper")
    let asr: any SpeechTranscriber = useWhisper ? WhisperEngine() : ASREngine(version: .v3)
    let pipeline = TranscriptionPipeline(asr: asr, diarizer: DiarizationEngine())
    print("Re-transcribing \(dir.lastPathComponent) (\(useWhisper ? "Whisper" : "Parakeet"))…")
    do {
        let out = try await pipeline.run(title: session.title, startedAt: session.startedAt,
                                         micURL: dir.appendingPathComponent(session.micTrackName),
                                         systemURL: dir.appendingPathComponent(session.systemTrackName),
                                         keyMoments: session.keyMoments)
        try Data(out.markdown.utf8).write(to: dir.appendingPathComponent(session.transcriptName))
        print("✅ transcript.md rewritten — speakers: \(out.speakers.joined(separator: ", "))")
    } catch {
        print("❌ pipeline failed: \(error)"); exit(1)
    }
    exit(0)
}

// `translate` — Canary speech translation of a session folder; prints only, writes nothing.
if args[1] == "translate", args.count > 4 {
    let dir = URL(fileURLWithPath: (args[2] as NSString).expandingTildeInPath, isDirectory: true)
    let md = try String(contentsOf: dir.appendingPathComponent("transcript.md"), encoding: .utf8)
    let t0 = Date()
    let segs = try await SessionTranslator.translate(transcript: md, micURL: dir.appendingPathComponent("mic.caf"),
                                                     systemURL: dir.appendingPathComponent("system.caf"),
                                                     source: args[3], target: args[4])
    print(TranscriptMerger.render(title: "\(dir.lastPathComponent) (\(args[3]) → \(args[4]))", startedAt: Date(),
                                  segments: segs, keyMoments: []))
    print("— \(Int(Date().timeIntervalSince(t0)))s")
    exit(0)
}

// `summarize` — LM Studio (or `--claude` CLI) summary of a session's transcript.md; prints only, writes nothing.
if args[1] == "summarize", args.count > 2 {
    let dir = URL(fileURLWithPath: (args[2] as NSString).expandingTildeInPath, isDirectory: true)
    let md = try String(contentsOf: dir.appendingPathComponent("transcript.md"), encoding: .utf8)
    let t0 = Date()
    if args.count > 3, args[3] == "--claude" {
        print(try await MeetingSummarizer.claude(transcript: md, title: dir.lastPathComponent,
                                                 model: args.count > 4 ? args[4] : "opus").markdown)
    } else {
        let llm = args.count > 3 ? MeetingSummarizer(model: args[3]) : MeetingSummarizer()
        guard await llm.isAvailable() else { print("❌ LM Studio not reachable at \(llm.endpoint)"); exit(1) }
        print(try await llm.summarize(transcript: md, title: dir.lastPathComponent).markdown)
    }
    print("— \(Int(Date().timeIntervalSince(t0)))s")
    exit(0)
}

// `detect` — Core Audio process list + meeting classification right now (read-only).
if args[1] == "detect" {
    let procs = MeetingDetector.audioProcesses()
    for p in procs { print("\(p.bundleID) pid=\(p.pid) in=\(p.isRunningInput) out=\(p.isRunningOutput)") }
    let m = MeetingDetector.classify(procs, windowTitles: MeetingDetector.windowTitles(forAppBundleID:))
    print("meeting:", m.map { "\($0.app) in \($0.host) → tap \(MeetingDetector.processObjects(matching: $0.bundlePrefixes).count) proc" } ?? "none")
    exit(0)
}

// `voices` — diarize files (read-only) and print cosine distances between every speaker
// embedding, within and across files. Tunes SpeakerLibrary.maxDistance (0.65).
if args[1] == "voices" {
    let diar = DiarizationEngine()
    var all: [(String, [Float])] = []
    for (i, path) in args.dropFirst(2).enumerated() {
        let d = try await diar.diarize(fileURL: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
        for (raw, e) in d.embeddings.sorted(by: { $0.key < $1.key }) {
            let secs = d.spans.filter { $0.rawSpeakerId == raw }.reduce(0) { $0 + $1.end - $1.start }
            print("f\(i):\(raw)  \(Int(secs))s")
            all.append(("f\(i):\(raw)", e))
        }
    }
    func dist(_ a: [Float], _ b: [Float]) -> Float {
        let dot = zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }
        let na = sqrt(a.reduce(0) { $0 + $1 * $1 }), nb = sqrt(b.reduce(0) { $0 + $1 * $1 })
        return 1 - dot / (na * nb)
    }
    for i in all.indices { for j in all.indices where j > i {
        print(String(format: "%@ ↔ %@  %.3f", all[i].0, all[j].0, dist(all[i].1, all[j].1)))
    } }
    exit(0)
}

// `transcribe` — run ASR + diarization on one audio file → markdown. Validates Stages 2-3
// end-to-end (first run downloads ~500MB of models from HuggingFace).
if args[1] == "transcribe" {
    guard args.count > 2 else { print("usage: SmokeTest transcribe <audiofile> [--whisper | --nemotron [lang]] [--vocab rules]"); exit(2) }
    let file = URL(fileURLWithPath: (args[2] as NSString).expandingTildeInPath)
    guard FileManager.default.fileExists(atPath: file.path) else {
        print("❌ no file at \(file.path)"); exit(1)
    }
    // Precheck openability with AVFoundation (FluidAudio uses ExtAudioFile internally,
    // which crashes on unsupported containers/paths). Friendly hint instead of a trap.
    do { _ = try AVAudioFile(forReading: file) }
    catch {
        print("❌ Core Audio can't open \(file.lastPathComponent): \(error.localizedDescription)")
        print("   Use .wav/.aiff/.m4a/.mp3. Known-good test:")
        print("     say -o /tmp/aside-test.aiff \"this is a test of the transcription engine\"")
        print("     swift run SmokeTest transcribe /tmp/aside-test.aiff")
        exit(1)
    }
    let useWhisper = args.contains("--whisper")
    // --vocab "<dictionary rules>": CTC boosting with Preferences-style rules (newline = \\n).
    let vocab = args.firstIndex(of: "--vocab").flatMap { args.count > $0 + 1 ? args[$0 + 1].replacingOccurrences(of: "\\n", with: "\n") : nil }
    let booster = vocab.map { v in VocabularyBooster { v } }
    let nemotronLang = args.firstIndex(of: "--nemotron").map { i in args.count > i + 1 && !args[i + 1].hasPrefix("-") ? args[i + 1] : "auto" }
    let engineName = useWhisper ? "Whisper large-v3-turbo" : nemotronLang.map { "Nemotron Unified 0.6B (\($0))" } ?? "Parakeet"
    print("ASR (\(engineName), first run downloads models) on \(file.lastPathComponent)…")
    do {
        let asr: any SpeechTranscriber = useWhisper ? WhisperEngine()
            : nemotronLang.map { NemotronEngine(language: $0, booster: booster) } ?? ASREngine(version: .v3, booster: booster)
        let t0 = Date()
        try await asr.ensureLoaded(progress: nil)
        print("loaded in \(Int(Date().timeIntervalSince(t0)))s")
        let t1 = Date()
        let segs = try await asr.transcribe(fileURL: file, defaultSpeaker: "Speaker")
        let md = TranscriptMerger.render(title: file.deletingPathExtension().lastPathComponent,
                                         startedAt: Date(), segments: segs, keyMoments: [])
        print("\n" + md)
        print("\n— \(segs.count) line(s) in \(String(format: "%.1f", Date().timeIntervalSince(t1)))s. One [00:00:00] block = no token timings.")
    } catch {
        print("❌ transcription failed: \(error)")
        exit(1)
    }
    exit(0)
}

// `check` — pure-logic verification, no audio/TCC. Merger + store round-trip.
if args[1] == "check" {
    TranscriptMerger.selfCheck()
    DictationFormatter.selfCheck()
    VocabularyBooster.selfCheck()
    try SpeakerLibrary.selfCheck()
    SessionTranslator.selfCheck()
    MeetingSummarizer.selfCheck()
    MeetingDetector.selfCheck()
    ObsidianExporter.selfCheck()
    try TrackStitcher.selfCheck()
    try LegacyMigration.selfCheck()
    let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("aside-store-check")
    try? FileManager.default.removeItem(at: tmp)
    let store = SessionStore(root: tmp)
    var session = Session(title: "Round Trip", startedAt: Date())
    session.keyMoments = [KeyMoment(offsetSeconds: 7, text: "ship it")]
    session.speakers = ["You", "Speaker 1"]
    try store.save(session)
    try store.writeTranscript("# Round Trip\n[00:00:07] **You:** hi\n[00:00:09] **Speaker 1:** yo\n", for: session)
    let back = store.recentSessions()
    assert(back.count == 1, "session persisted")
    assert(back[0].keyMoments.first?.text == "ship it", "key moment round-trips")
    assert(FileManager.default.fileExists(atPath: store.folder(for: session).appendingPathComponent("transcript.md").path), "transcript written")
    let lib = SpeakerLibrary(url: tmp.appendingPathComponent("speakers.json"))
    try store.saveVoices(["Speaker 1": [1, 0, 0]], for: session)
    let renamed = try store.renameSpeaker("Speaker 1", to: "Ana", in: session, library: lib)
    precondition(renamed.speakers == ["You", "Ana"], "rename: roster")
    precondition(lib.names(for: ["S1": [1, 0, 0]]) == ["S1": "Ana"], "rename: voice learned")
    print("✅ TranscriptMerger + DictationFormatter + VocabularyBooster + SpeakerLibrary + SessionTranslator + MeetingSummarizer + ObsidianExporter + MeetingDetector + TrackStitcher + LegacyMigration selfChecks + SessionStore round-trip PASS")
    exit(0)
}

guard #available(macOS 14.2, *) else {
    print("requires macOS 14.2+ for Core Audio process taps")
    exit(1)
}

let seconds = args.count > 2 ? (Double(args[2]) ?? 10) : 10
let outDir = URL(fileURLWithPath: args.count > 3 ? args[3] : "/tmp/aside-test")
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
let sysURL = outDir.appendingPathComponent("system.caf")
let micURL = outDir.appendingPathComponent("mic.caf")
try? FileManager.default.removeItem(at: sysURL)
try? FileManager.default.removeItem(at: micURL)

let systemTap = ProcessTapCapturer()
let mic = MicCapturer()

print("▶︎ Recording \(seconds)s → \(outDir.path)")
print("  (play a video for system audio; talk for mic)")
do { try systemTap.start(outputURL: sysURL) } catch { print("⚠️ system tap failed: \(error)") }
do { try mic.start(outputURL: micURL) } catch { print("⚠️ mic failed: \(error)") }

Thread.sleep(forTimeInterval: seconds)
systemTap.stop()
mic.stop()
Thread.sleep(forTimeInterval: 0.3) // let the last writes flush

let floor: Float = 1e-4
var ok = true
for (name, url) in [("system", sysURL), ("mic", micURL)] {
    if let (r, dur) = rms(url) {
        let db = r > 0 ? 20 * log10(r) : -120
        let verdict = r > floor ? "✅ audio" : "❌ SILENT"
        print(String(format: "%@: %.2fs  RMS=%.5f (%.1f dBFS)  %@", name, dur, r, db, verdict))
        if r <= floor { ok = false }
    } else {
        print("\(name): ❌ missing / unreadable")
        ok = false
    }
}
print(ok ? "PASS" : "FAIL")
exit(ok ? 0 : 1)
