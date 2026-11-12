# Aside — assistant working notes

On-device Mac meeting transcriber (Trace-style, formerly TraceClone — first launch migrates `App Support/TraceClone` + `com.nox.traceclone` prefs via `LegacyMigration`): captures mic + system
audio, transcribes + diarizes on-device (FluidAudio/Parakeet), markdown transcript with
inline ⌘K key moments, bottom overlay bar + menu-bar session list. Non-sandboxed,
Developer-ID/ad-hoc, personal use.

## Build & run
```
cd trace-clone
swift build 2>&1 | tail -8                  # compile check
scripts/build-app.sh                        # -> build/Aside.app (ad-hoc signed)
open build/Aside.app                    # menu-bar agent (waveform icon, no Dock icon)
```
- Engine/no-UI checks: `swift run SmokeTest <check | record [s] [dir] | transcribe <file> [--whisper | --nemotron [lang]] [--vocab rules] | voices <audio>... | translate <session> <src> <dst> | summarize <session> [--claude [model]] | detect | retranscribe <session>>`.
  `translate`/`summarize`/`detect`/`voices` print only. **`retranscribe` OVERWRITES transcript.md — never run it on a real session; copy the folder first.**
  - `check` = pure-logic (merger + store), no TCC. `transcribe <file>` = ASR+diarize one file
    (first run downloads ~500MB models). `record` is a bare CLI → **unreliable for capture**
    (no Info.plist usage strings → TCC may hard-crash/deny); use the .app to test capture.
- Bundle id `com.nox.aside`. Sessions: `~/Library/Application Support/Aside/Sessions/<stamp>_<title>/`
  (mic.caf, system.caf, transcript.md, meta.json).

## Permissions (TCC)
Two surfaces, prompted on first record by the .app (Info.plist has the usage strings):
**Microphone** + **System Audio Recording** (Core Audio process tap, macOS 14.4+ — "never
records the screen"). Ad-hoc resign on each rebuild invalidates grants → reset before relaunch:
```
tccutil reset Microphone com.nox.aside
# System Audio Recording: re-toggle in System Settings ▸ Privacy if it stops prompting.
```

## Diagnostic log
`DebugLog.log(...)` → `/tmp/aside.log`. Greps: `tap:` `mic:` (capture start/stop/format),
`asr:` `diarize:` (model load + counts), `keymoment:`, `coordinator:`, `launch:`.

## Layout
- `Sources/AsideCore` (library): `AudioTap/` (ProcessTapCapturer = global Core Audio tap +
  aggregate device; MicCapturer = AVAudioEngine; CoreAudioHelpers), `Transcription/`
  (ASREngine, DiarizationEngine, TranscriptionPipeline, TranscriptMerger = pure logic +
  selfCheck), `Model/` (Session, SessionStore).
- `Sources/AsideApp` (executable): AppDelegate, RecordingCoordinator (session spine),
  OverlayController (NoteBarPanel + AppKit bar), StatusItemController, Preferences, Shortcuts.
- `Sources/SmokeTest`: CLI verifier.
- External API pins: FluidAudio 0.18.3, argmax-oss-swift (WhisperKit) 1.1.1, KeyboardShortcuts
  3.1 (older notes for 0.15.3) live in `NOTES-api.md`. Don't re-guess them.

## Status / deferred
Done + compiles + boots: capture (1), batch ASR (2), diarization (3), overlay+hotkeys (4),
key moments (5), menu bar (6), **live recap streaming (7)** — `LiveRecap` +
`StreamingModelVariant.parakeetEou160ms`, fed via `ProcessTapCapturer.onPCM` (deep-copied
buffers) → bar shows rolling text; **model-download progress (8a)** — bar shows "Downloading
speech model… N%". **Verified on-device:** model download/load/ANE + batch ASR (accurate text, tokenTimings,
pause-split timestamps) AND a full real-meeting run — mic + system capture, diarization
(You/Them/Speaker 1/2), key moment inline. **Known bug fixed (verify pending):** on a 13-min
meeting the system track truncated at ~6.5 min — root cause was the live-recap code
allocating an AVAudioPCMBuffer in the realtime IO callback, stalling the proc. Fixed: IO
callback now only memcpy's into `RawAudioRing` (preallocated); a drain timer rebuilds buffers
off-thread. Added a default-output-device-change listener that logs (Bluetooth/AirPods switch
is the alternate truncation cause — grep `tap: default system output device CHANGED`).
**Deferred (Stage 8b):** host-time track alignment + key-moment origin (currently wall-clock).
**Done — WhisperKit "Best" engine:** `WhisperEngine` (argmaxinc/argmax-oss-swift v1.0.0,
product `WhisperKit`, model `large-v3-v20240930_turbo`) behind a Preferences toggle
(`aside.transcriptEngine` = fast/best). Both engines conform to `SpeechTranscriber`; the
coordinator picks per-pref; `TranscriptionPipeline.asr` is `any SpeechTranscriber`. Verified
end-to-end via `SmokeTest transcribe <file> --whisper` (clean output after stripping Whisper
`<|…|>` special/timestamp tokens — more accurate than Parakeet). Parakeet stays the live-recap
engine; diarization (FluidAudio) unchanged. **Deferred (Stage 8b):** host-time track alignment
+ key-moment origin (currently wall-clock; drift measured ~0.2 s over 380 s, so low priority).
**Done — Stage 9 "Flow" dictation (Wispr Flow clone, verify pending):** hold Fn (🌐) anywhere →
speak → release → cleaned text pasted at cursor (pasteboard snapshot/restore + synthetic ⌘V —
needs **Accessibility**, prompted at launch); quick-tap Fn = hands-free, tap again to finish.
`AsideApp/Dictation/` (DictationController, FnKeyMonitor = NSEvent flagsChanged keyCode 63,
TextInserter, DictationHUD pill w/ live waveform, DictationHistory → App Support
`dictations.json` + menu-bar "Recent Dictations") + `AsideCore/Transcription/DictationFormatter`
(filler strip + `aside.dictionary` rules; selfCheck wired into `SmokeTest check`). Reuses the
meeting engine prefs (fast/best); Parakeet preloaded at launch. New prefs keys: `aside.fnDictation`
(default on), `aside.dictationSounds`, `aside.dictionary`. Grep log: `dictation:`. User setup: System
Settings ▸ Keyboard ▸ "Press 🌐 key" → "Do Nothing". Design:
`docs/superpowers/specs/2026-07-04-flow-dictation-design.md`.
**Done — Stage 10 AI polish (pref `aside.aiPolish`, default off):** `Dictation/TextPolisher.swift`
uses Apple FoundationModels (`SystemLanguageModel` / `LanguageModelSession`, macOS 26, no SPM
dep) to rewrite dictation into clean prose; any failure/unavailability falls back to raw text
(grep `polish:`). **This Mac has Apple Intelligence OFF** → model reports
`appleIntelligenceNotEnabled`; prefs shows orange warning when toggle on + model missing.
Probe: `swift /tmp/polish-probe.swift` pattern (top-level await works).
**Fixed (verify pending) — chipmunk system track:** with AirPods in a meeting (Bluetooth HFP)
the output device clocks at 24 kHz but the tap ASBD still reports 48 kHz; IO callbacks arrive
at the aggregate's clock (frame counts matched the 24 kHz mic exactly), so the 48 kHz-header
file played at 2×. Fix: ProcessTapCapturer reads `kAudioDevicePropertyNominalSampleRate` off
the aggregate and overrides the ASBD rate (grep `tap: aggregate clock`). Damaged sessions were
recovered by patching the CAF `desc` sample-rate float (offset 20, BE f64) on copies
(`system-fixed.caf`). Mid-recording device switch: tap/mic restart into segments, `TrackStitcher` joins them (`50521b8`, selfCheck only — verify on a real AirPods switch).
**Done — Nov 2026 batch (commits after `b8306b3`):**
- Engines: `NemotronEngine` (Nemotron Unified 0.6B, pref `aside.transcriptEngine`=nemotron + `aside.language`).
  `VocabularyBooster` = CTC 110m rescoring with `aside.dictionary` terms (cbw 0, minSim 0.7) + explicit
  `misheard -> Right` rules; Parakeet + Nemotron only (Whisper has no CTC timings). Grep `vocab:`.
- Speakers: `SpeakerLibrary` (`App Support/Aside/speakers.json`, cosine ≤ 0.3 — measured; same voice
  0.18–0.22, different people ≥ 0.38). Menu ▸ session ▸ Name Speaker renames + learns. voices.json per session.
- Live recap shows `Speaker N ·` from streaming Sortformer (balancedV2_1).
- `SessionTranslator`: Canary 1B v2 (int4, en↔24 langs) on VAD utterances ≤ 14 s (per-line slicing
  hallucinated). Menu ▸ Translate → `transcript.<lang>.md`. ~100 s per 11-min meeting (debug).
- `MeetingNotes`: LM Studio (`aside.llmModel` qwen/qwen3.5-9b, `aside.llmEndpoint`) → `summary.md`;
  Qwen3.5 returns structured JSON in `reasoning_content`. Then Obsidian note → folder picked in Prefs (`aside.obsidianFolder`, any vault; opened via `obsidian://open?path=`). Model picker lists `<aside.llmEndpoint>/models` (LM Studio or Ollama).
  Alt provider `aside.llmProvider`=claude: `MeetingSummarizer.claude` runs `claude -p --safe-mode --tools ""
  --json-schema` via login zsh (model `aside.claudeModel`, default opus; ~13 s / 11k chars). Transcript leaves device.
  Grep `summary:` `obsidian:`.
- `MeetingDetector` (pref `aside.autoDetect`): Teams mic-in, or Meet tab title in Chrome/Arc/Safari (needs
  Accessibility) → bar prompt, click = record with per-app tap (`ProcessTapCapturer.bundlePrefixes`,
  global fallback). Grep `detect:` `tap: per-app`. **Unverified on a real call.**
- `CalendarContext` (Calendar full access): session title + attendees from the event happening now.
- Launch at login: SMAppService toggle in Preferences ▸ General.
