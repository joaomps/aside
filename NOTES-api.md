# Verified external API reference (source-checked 2026-06-14)

Authoritative pins for the deps. Supersedes any stale README. Don't re-guess these.

## FluidAudio — v0.15.3 (README's 0.12.4 is STALE)
`.package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.15.3")` · product `FluidAudio` · `import FluidAudio` · macOS 14+.

### ASR (batch)
```swift
let models = try await AsrModels.downloadAndLoad(version: .v3)  // .v2 = English-only
let asr = AsrManager(config: .default)                          // AsrManager is an ACTOR
try await asr.loadModels(models)
var state = try TdtDecoderState()                               // one per file; REQUIRED inout
let r = try await asr.transcribe(url, decoderState: &state, language: nil)  // ASRResult
// r.text: String ; r.tokenTimings: [TokenTiming]? (token, startTime, endTime: TimeInterval)
// NO segment type — build segments by grouping tokenTimings.
```
- README quickstart `transcribe(samples)` with no decoderState is STALE — every overload needs `decoderState: &state`.
- URL overload auto-resamples to 16k mono and auto-chunks files > ~30s.
- Streaming (live recap): see streaming section below.

### Streaming ASR (live recap, Stage 7) — verified from source
`StreamingAsrManager` **protocol (Actor)**: `loadModels() async throws`,
`appendAudio(_ AVAudioPCMBuffer) throws`, `processBufferedAudio() async throws`,
`finish() async throws -> String`, `setPartialTranscriptCallback(@escaping @Sendable (String)->Void)`,
`getPartialTranscript()`, `reset()`, `cleanup() async`.
Create: `StreamingModelVariant.parakeetEou160ms.createManager()` (120M EOU, ~160 ms latency).
`SlidingWindowAsrManager` (TDT) does **not** conform — it's offline-encoder + overlap windows.
appendAudio accepts any format (resampled to 16k internally); the partial callback fires
**off-main** → hop to MainActor before touching UI.

### Download progress (Stage 8a) — verified from source
`AsrModels.downloadAndLoad(version:progressHandler:)`. `DownloadUtils.ProgressHandler = @Sendable (DownloadUtils.DownloadProgress) -> Void`,
called **off-main**. `DownloadProgress.fractionCompleted: Double`, `.phase` (`.downloading(completedFiles,totalFiles)` / `.compiling(modelName)`).
`DownloadUtils.enforceOffline: Bool` = refuse network (bundle-only mode).

### Diarization (batch, "Speaker N")
```swift
let manager = OfflineDiarizerManager(config: OfflineDiarizerConfig())  // @available(macOS 14,*), async
try await manager.prepareModels()                  // first-run HF download
let result = try await manager.process(fileURL)     // URL overload resamples internally
for s in result.segments { /* s.speakerId: String, s.startTimeSeconds/endTimeSeconds: Float */ }
```
- `AudioConverter().resampleAudioFile(url) -> [Float]` @16k mono (SYNC throws) if converting yourself.
- Three diarizers exist; use **OfflineDiarizerManager** (batch VBx) for a finished recording. Don't mix model types.

## KeyboardShortcuts — v3.0.0
`.package(url: "https://github.com/sindresorhus/KeyboardShortcuts", from: "3.0.0")` · `import KeyboardShortcuts` · macOS 10.15+ · **no Accessibility permission**.
```swift
extension KeyboardShortcuts.Name {
    static let toggleRecording = Self("toggleRecording", initial: .init(.r, modifiers: .command)) // ⌘R
    static let summonOverlay   = Self("summonOverlay")
}
KeyboardShortcuts.onKeyDown(for: .toggleRecording) { ... }   // MainActor-isolated
KeyboardShortcuts.Recorder("Toggle:", name: .toggleRecording) // SwiftUI rebind UI
```
- v3 BREAKING: `initial:` (was `default:`). Package is swift-tools 6.2 / Swift 6 mode — fine to consume from a 5.9 package.

## Overlay panel — system AppKit, no SPM
`NSPanel` subclass, styleMask `[.borderless, .nonactivatingPanel, .fullSizeContentView]`.
- `hidesOnDeactivate = false` (LOAD-BEARING — app is never active LSUIElement).
- `level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)))` (==.statusBar==25).
- `collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]` — **`.fullScreenAuxiliary` is what shows over fullscreen**, not the level.
- `canBecomeKey` = toggled flag (`allowKey`), false by default; true only while the ⌘K note field is focused. `canBecomeMain` = false.
- show: `orderFrontRegardless()` (not orderFront). note mode: `allowKey=true; makeKeyAndOrderFront(nil); makeFirstResponder(field)`. exit: `makeFirstResponder(nil); allowKey=false; resignKey()`.
- Position bottom-center on cursor-screen `visibleFrame`; recompute on `NSApplication.didChangeScreenParametersNotification`.
- NSHostingView in a non-key .nonactivatingPanel: @Observed/@EnvironmentObject may not propagate — rebuild the host on state change (Workbench DisplayManager pattern).

## ScreenCaptureKit fallback — system framework, no SPM (only if Core Audio tap fails on-device)
`SCStream` + `SCContentFilter(display:excludingApplications:[],exceptingWindows:[])`, `cfg.capturesAudio=true`, `cfg.excludesCurrentProcessAudio=true`, `cfg.sampleRate=48000` (16k NOT guaranteed — downsample after), register ONLY `.audio` output. Permission = Screen Recording TCC (no Info.plist key; `CGPreflightScreenCaptureAccess()`/`CGRequestScreenCaptureAccess()`). CMSampleBuffer→PCM: copy `floatChannelData` out SYNCHRONOUSLY in the callback (bufferListNoCopy aliases recycled memory).
