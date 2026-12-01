# Aside

**On-device voice OS for your Mac** — push-to-talk dictation and a meeting transcriber,
in one menu-bar app. Everything
runs locally: no audio, text, or telemetry ever leaves the machine.

- **Dictation (Flow mode)** — hold **Fn (🌐)** in *any* app → speak → release → cleaned-up
  text is pasted at your cursor. Quick-tap Fn for hands-free. Live waveform pill at the
  bottom of the screen, personal dictionary, dictation history, optional on-device AI
  polish (Apple Intelligence).
- **Meeting transcriber (Meeting mode)** — captures your mic *and* system audio (Zoom, Meet,
  anything), transcribes + diarizes on-device, writes a timestamped markdown transcript
  with inline ⌘K key moments, shows a live recap bar while recording.

---

## Table of contents

1. [Quick install](#quick-install)
2. [Using it](#using-it)
3. [Without the app: Python recorder](#without-the-app-python-recorder)
4. [Architecture](#architecture)
5. [How dictation works, in detail](#how-dictation-works-in-detail)
6. [How meeting capture works, in detail](#how-meeting-capture-works-in-detail)
7. [The text-cleanup pipeline](#the-text-cleanup-pipeline)
8. [Project layout](#project-layout)
9. [Engineering notes & war stories](#engineering-notes--war-stories)
10. [Verification & debugging](#verification--debugging)
11. [Future improvements](#future-improvements)
12. [Publishing your own fork](#publishing-your-own-fork)

---

## Quick install

**Requirements**

| Thing | Version | Why |
|---|---|---|
| macOS | 14.4+ | Core Audio process taps (system-audio capture) |
| macOS | 26+ *(optional)* | On-device AI polish (Apple FoundationModels) |
| Chip | Apple Silicon strongly recommended | ASR runs on the ANE via CoreML |
| Xcode / CLT | Swift 5.9+ toolchain | build |
| Disk | ~0.5–1.5 GB | speech models, downloaded once on first use |

**Build & run**

```bash
git clone https://github.com/joaomps/aside.git
cd aside
scripts/build-app.sh          # swift build + wraps build/Aside.app (ad-hoc signed)
open build/Aside.app     # menu-bar waveform icon appears; no Dock icon
```

**One-time setup (2 minutes)**

1. **Microphone** — prompted on first record/dictation. Accept.
2. **Accessibility** — prompted at launch. Needed to watch the Fn key globally and to
   synthesize the ⌘V that inserts dictated text. *System Settings ▸ Privacy & Security ▸
   Accessibility → enable Aside.*
3. **System Audio Recording** — prompted on first meeting recording only (per Apple: this
   "never records the screen").
4. **Free the 🌐 key** — System Settings ▸ Keyboard ▸ *"Press 🌐 key"* → **Do Nothing**
   (stops the emoji picker fighting your dictation key).
5. *(Optional)* enable **Apple Intelligence** for the AI-polish pass.

First dictation/transcription downloads the speech models from HuggingFace
(Parakeet ~500 MB; Whisper ~1 GB if you pick "Best"), then everything is offline.

> ⚠️ Rebuilding re-signs the app ad-hoc, which **invalidates TCC grants**. After a rebuild:
> `tccutil reset Microphone com.nox.aside` and re-toggle Accessibility.

---

## Using it

| Action | How |
|---|---|
| Dictate | Hold **Fn (🌐)**, speak, release → text pastes at cursor |
| Hands-free dictation | Quick-tap **Fn** → keeps listening → tap again to finish |
| Alternate dictation key | Preferences ▸ Dictation → record any hold-key |
| Personal dictionary | Preferences ▸ Dictionary — `misheard -> Replacement`, or a bare word to force casing (`SaaS`) |
| AI polish | Preferences ▸ Dictation → toggle (needs Apple Intelligence) |
| Record a meeting | ⌥⌘R (or menu bar ▸ Start Recording) |
| Flag a key moment | ⌥⌘K while recording, type note, ⏎ |
| Recent dictations | Menu bar ▸ Recent Dictations → click to copy |
| Transcripts | Menu bar ▸ Recent Sessions → Open / Copy / Reveal |

Sessions land in `~/Library/Application Support/Aside/Sessions/<stamp>_<title>/`
(`mic.caf`, `system.caf`, `transcript.md`, `meta.json`). Dictation history:
`~/Library/Application Support/Aside/dictations.json`.

---

## Without the app: Python recorder

When the app can't run, `scripts/aside-rec.py` does the meeting part from a terminal:
it records mic + system audio, transcribes on-device, and writes the same markdown notes.
Needs [uv](https://docs.astral.sh/uv/) (it installs the Python deps itself) and, for the
summary, the `claude` CLI logged in.

```bash
uv run scripts/aside-rec.py "Weekly sync"   # Ctrl+C stops recording
uv run scripts/aside-rec.py --menubar       # 🎙 menu-bar icon: Start/Stop recording, Open last notes
uv run scripts/aside-rec.py --no-summary    # transcript only, nothing leaves the machine
uv run scripts/aside-rec.py --from "$HOME/Documents/Aside/2026-12-01 1400 Weekly sync"  # re-process
```

- **Menu-bar mode:** the icon shows `● 12:34` while recording (`mic only` if system audio failed),
  then the current step (`⬇ model` on first run, `transcribing mic`, `summarizing`) and `🎙 ✓` when
  the notes are ready. It asks for a meeting title when you press Start.
- **Settings:** the menu-bar **Settings** submenu picks the Claude model, the notes folder
  and summary on/off. Choices are saved to `scripts/aside-rec.json` (next to the script,
  git-ignored) and used by the command line too; flags override them. To start from the sample:
  `cp scripts/aside-rec.example.json scripts/aside-rec.json`.
  A new recording can start once the previous one has finished processing.
- **Only python3, no uv** (needs Python 3.10+, e.g. `brew install python`; macOS's own
  `/usr/bin/python3` is 3.9 and too old):

  ```bash
  python3 -m venv ~/.aside-venv
  ~/.aside-venv/bin/pip install numpy sounddevice parakeet-mlx rumps \
      pyobjc-framework-ScreenCaptureKit pyobjc-framework-CoreMedia
  ~/.aside-venv/bin/python scripts/aside-rec.py --menubar
  ```
- **Output:** one folder per meeting in `~/Documents/Aside/` with `mic.wav`, `system.wav` and
  `transcript.md` (Summary, Decisions, Action Items, then the transcript). Audio is written as it
  records, so a crash keeps it; `--from` re-runs transcription and summary.
- **System audio** comes from ScreenCaptureKit, so your terminal app needs Screen Recording
  permission (System Settings ▸ Privacy & Security).
- **Speakers:** mic lines are "You", system-audio lines are "Them" (no per-person diarization).
  Without headphones, mic lines that repeat what "Them" said at the same time are dropped.
- **Summary** uses the same prompt and `claude -p` call as the app; `--model opus|sonnet|haiku`.

---

## Architecture

Two features share one engine stack. Nothing talks to the network except the one-time
model download.

```mermaid
flowchart TB
    subgraph triggers["Input triggers"]
        FN["Fn/🌐 key<br/>(FnKeyMonitor — NSEvent flagsChanged, keyCode 63)"]
        KS["Recordable hold-key<br/>(KeyboardShortcuts .dictate)"]
        HK["⌥⌘R meeting hotkey<br/>(KeyboardShortcuts)"]
    end

    subgraph dictation["Flow mode (dictation)"]
        DC["DictationController<br/>state machine"]
        HUD["DictationHUD<br/>waveform pill"]
        TI["TextInserter<br/>pasteboard + synthetic ⌘V"]
        HIST["DictationHistory<br/>dictations.json"]
    end

    subgraph meeting["Meeting mode (meetings)"]
        RC["RecordingCoordinator<br/>session spine"]
        TAP["ProcessTapCapturer<br/>system audio (Core Audio tap)"]
        LR["LiveRecap<br/>streaming Parakeet EOU"]
        BAR["OverlayController<br/>bottom bar + ⌘K notes"]
        PIPE["TranscriptionPipeline<br/>ASR + diarization → markdown"]
    end

    subgraph engines["Shared on-device engines (AsideCore)"]
        MIC["MicCapturer<br/>AVAudioEngine"]
        ASR["ASREngine — Parakeet TDT<br/>(FluidAudio, CoreML/ANE)"]
        WHI["WhisperEngine — large-v3-turbo<br/>(WhisperKit, CoreML/ANE)"]
        DIA["DiarizationEngine<br/>(FluidAudio VBx)"]
        FMT["DictationFormatter<br/>fillers + dictionary (pure logic)"]
        POL["TextPolisher<br/>Apple FoundationModels (macOS 26)"]
    end

    FN --> DC
    KS --> DC
    HK --> RC
    DC --> MIC
    DC --> HUD
    DC -->|"fast pref"| ASR
    DC -->|"best pref"| WHI
    DC --> FMT --> POL --> TI
    DC --> HIST
    RC --> MIC
    RC --> TAP
    RC --> LR
    RC --> BAR
    RC --> PIPE
    PIPE --> ASR
    PIPE --> WHI
    PIPE --> DIA
```

Both ASR engines implement one protocol, so every consumer is engine-agnostic:

```swift
public protocol SpeechTranscriber: Sendable {
    func ensureLoaded(progress: (@Sendable (Double) -> Void)?) async throws
    func transcribe(fileURL: URL, defaultSpeaker: String) async throws -> [TranscriptSegment]
}
```

---

## How dictation works, in detail

### The happy path

```mermaid
sequenceDiagram
    actor U as User
    participant FM as FnKeyMonitor
    participant DC as DictationController
    participant MIC as MicCapturer
    participant HUD as DictationHUD
    participant ASR as SpeechTranscriber
    participant FMT as DictationFormatter
    participant POL as TextPolisher
    participant TI as TextInserter
    participant APP as Frontmost app

    U->>FM: press Fn (flagsChanged, keyCode 63)
    FM->>DC: fnDown()
    DC->>MIC: start → /tmp/tc-dictation.caf
    DC->>HUD: showListening (waveform pill)
    MIC-->>HUD: RMS level per buffer (audio thread → main)
    U->>FM: release Fn
    FM->>DC: fnUp()
    Note over DC: held ≥ 0.35 s → finish()<br/>audio < 0.4 s → discard (accidental press)
    DC->>MIC: stop
    DC->>HUD: "Transcribing…"
    DC->>ASR: transcribe(file) — Parakeet or Whisper per pref
    ASR-->>DC: [TranscriptSegment]
    DC->>FMT: format(text, dictionary rules)
    opt aside.aiPolish on + Apple Intelligence available
        DC->>HUD: "Polishing…"
        DC->>POL: polish(text) — on-device LLM rewrite
    end
    DC->>TI: insert(text)
    TI->>TI: snapshot pasteboard (all items, all types)
    TI->>APP: set pasteboard + synthetic ⌘V (CGEvent, HID tap)
    TI->>TI: restore pasteboard after 0.6 s
    DC->>HUD: flash "✓ Inserted" (1.1 s)
```

### The state machine

Hold vs tap is decided by **time between down and up** (0.35 s threshold); an
accidental press is filtered by **captured audio length** (0.4 s minimum).

```mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> Listening : Fn down / hold-key down (mic starts immediately)
    Listening --> HandsFree : Fn up under 0.35 s (tap) — mic keeps running
    Listening --> Transcribing : Fn up after 0.35 s (push-to-talk release)
    HandsFree --> Transcribing : Fn tapped again
    Transcribing --> Idle : text inserted / flash shown
    Listening --> Idle : audio under 0.4 s (discard)
```

Key detail: the mic starts on **key-down**, before we know if it's a tap or a hold —
so no spoken audio is ever lost to the disambiguation window.

### Text insertion without stealing focus

Typing text into "whatever app is focused" is the trick that makes Flow feel magic.
Aside's approach:

1. The HUD pill is a `NSPanel` with `.nonactivatingPanel` — Aside itself is an
   `LSUIElement` agent that is **never the active app**, so the user's cursor never
   moves.
2. `TextInserter` snapshots the pasteboard (every item, every representation), writes
   the dictated string, waits 50 ms so the target app observes the change, then posts
   ⌘V as two `CGEvent`s (`virtualKey 9`, `.maskCommand`) on the HID event tap.
3. 0.6 s later the original pasteboard contents are restored — your clipboard survives.
4. No Accessibility permission yet? Graceful fallback: the text stays on the clipboard,
   the pill says so, and the system permission prompt is triggered.

Paste (one event) was chosen over per-character keystroke synthesis: instant for long
text, immune to keyboard-layout mapping, and the clipboard restore removes its main
downside.

---

## How meeting capture works, in detail

```mermaid
flowchart LR
    subgraph capture["While recording"]
        SYS["System audio<br/>Core Audio process tap +<br/>aggregate device"] --> RING["RawAudioRing<br/>preallocated ring buffer<br/>(memcpy only in IO callback)"]
        RING -->|"drain timer, off-thread"| REC["LiveRecap<br/>streaming Parakeet EOU (~160 ms)"]
        SYS --> SCAF["system.caf"]
        MIC["Mic<br/>AVAudioEngine"] --> MCAF["mic.caf"]
        REC --> BAR2["overlay bar:<br/>rolling recap text"]
        KM["⌘K note field"] --> KMS["key moments<br/>(wall-clock offsets)"]
    end

    subgraph post["On stop (batch, on-device)"]
        SCAF --> ASR2["ASR<br/>Parakeet or Whisper"]
        MCAF --> ASR2
        SCAF --> DIA2["Diarizer<br/>You / Them / Speaker N"]
        MCAF --> DIA2
        ASR2 --> MERGE["TranscriptMerger<br/>merge tracks + speakers +<br/>inline key moments"]
        DIA2 --> MERGE
        KMS --> MERGE
        MERGE --> MD["transcript.md<br/>timestamped markdown"]
    end
```

- **System audio** uses the macOS 14.4+ *process tap* API (`ProcessTapCapturer`): a
  global tap feeding an aggregate device — the sanctioned "record what the Mac plays"
  path that never touches the screen.
- **Mic** is a separate `AVAudioEngine` graph with its own clock; tracks are reconciled
  by shared start time (host-time alignment is a listed future upgrade; measured drift
  ~0.2 s over 380 s).
- **Live recap** streams deep-copied PCM buffers into FluidAudio's streaming Parakeet
  (`parakeetEou160ms`) so the overlay bar shows rolling text while you're still in the
  meeting.
- Both tracks are transcribed and diarized after the fact; `TranscriptMerger` (pure
  logic, self-checked) interleaves segments, labels speakers, and drops ⌘K key moments
  inline at their timestamps.

---

## The text-cleanup pipeline

Dictated speech goes through up to three passes before touching your cursor:

```mermaid
flowchart TB
    RAW["raw ASR text<br/><i>“so um send it Tuesday no wait Wednesday and tell jon we're on track”</i>"]
    RAW --> F1["<b>1 · DictationFormatter (always, ~0 ms)</b><br/>strip fillers (um/uh/erm/hmm…, lookarounds protect “umbrella”)<br/>collapse whitespace · fix “word ,” spacing<br/>apply dictionary rules (regex, word-boundary, case-insensitive)<br/>capitalize first letter"]
    F1 --> F2["<b>2 · Personal dictionary</b> (part of pass 1)<br/><code>jon -> John</code> · bare <code>SaaS</code> forces casing"]
    F2 --> F3["<b>3 · TextPolisher (opt-in, ~1 s)</b><br/>Apple FoundationModels on-device LLM<br/>removes false starts & self-corrections<br/>(keeps the corrected version), splits run-ons,<br/>never adds content · any failure → falls back to pass-2 text"]
    F3 --> OUT["<i>“Send it Wednesday and tell John we're on track.”</i>"]
```

`DictationFormatter` is pure logic living in `AsideCore` with a `selfCheck()` asserting
the tricky cases (filler at sentence start, `umbrella` survives, orphaned commas, rule
parsing) — run via `swift run SmokeTest check`.

`TextPolisher` sends the model **instructions that forbid answering questions contained
in the dictation** — otherwise "can you check the notes?" comes back as "Sure! …".
Temperature 0.3. Unavailable Apple Intelligence, guardrail refusals, and context
overflows all degrade to the unpolished text; dictation never fails because of the LLM.

---

## Project layout

```
aside/
├── Package.swift                  # SPM: FluidAudio 0.15.3, WhisperKit 1.0, KeyboardShortcuts 3
├── Sources/
│   ├── AsideCore/                 # library — no AppKit UI, reusable & testable
│   │   ├── AudioTap/
│   │   │   ├── ProcessTapCapturer.swift   # system audio: process tap + aggregate device
│   │   │   ├── MicCapturer.swift          # AVAudioEngine input → .caf (+ RMS level cb)
│   │   │   ├── RawAudioRing.swift         # preallocated ring for the realtime callback
│   │   │   └── CoreAudioHelpers.swift
│   │   ├── Transcription/
│   │   │   ├── SpeechTranscriber.swift    # the engine protocol
│   │   │   ├── ASREngine.swift            # Parakeet TDT (fast) — token→line grouping
│   │   │   ├── WhisperEngine.swift        # Whisper large-v3-turbo (best)
│   │   │   ├── DiarizationEngine.swift    # speaker separation
│   │   │   ├── TranscriptionPipeline.swift
│   │   │   ├── TranscriptMerger.swift     # pure logic + selfCheck
│   │   │   └── DictationFormatter.swift   # pure logic + selfCheck
│   │   └── Model/                         # Session, SessionStore
│   ├── AsideApp/             # the menu-bar app
│   │   ├── AppDelegate.swift              # wiring
│   │   ├── RecordingCoordinator.swift     # meeting session spine
│   │   ├── OverlayController.swift        # meeting bar + ⌘K note field
│   │   ├── StatusItemController.swift     # menu bar
│   │   ├── Preferences.swift              # SwiftUI prefs window
│   │   ├── Shortcuts.swift                # KeyboardShortcuts names
│   │   ├── LiveRecap.swift                # streaming ASR feed
│   │   └── Dictation/
│   │       ├── DictationController.swift  # PTT/hands-free state machine
│   │       ├── FnKeyMonitor.swift         # global Fn watcher
│   │       ├── TextInserter.swift         # paste + clipboard restore
│   │       ├── TextPolisher.swift         # FoundationModels rewrite
│   │       ├── DictationHUD.swift         # waveform pill
│   │       └── DictationHistory.swift
│   └── SmokeTest/                 # CLI verifier (check / record / transcribe)
├── scripts/build-app.sh           # SPM binary → .app bundle, ad-hoc signed
├── Resources/Info.plist           # TCC usage strings, LSUIElement
└── docs/superpowers/specs/        # design docs
```

Preference keys (all under `defaults read com.nox.aside`): `aside.transcriptEngine`
(fast/best), `aside.modelVersion` (v3/v2), `aside.fnDictation`, `aside.dictationSounds`,
`aside.aiPolish`, `aside.dictionary`, `aside.showBarWhileRecording`.

---

## Engineering notes & war stories

Things that were non-obvious and will bite anyone rebuilding this:

- **Never allocate in the realtime IO callback.** The original live-recap code created
  an `AVAudioPCMBuffer` inside the Core Audio callback; on a 13-minute meeting the
  system track silently truncated at ~6.5 min because the IO proc stalled. Fix:
  callback only `memcpy`s into a preallocated `RawAudioRing`; a timer drains and
  rebuilds buffers off-thread.
- **The overlay/HUD panel recipe** (`NSPanel`, `.nonactivatingPanel`,
  `hidesOnDeactivate = false`, level `.statusBar`, collectionBehavior
  `.fullScreenAuxiliary + .canJoinAllSpaces`) is load-bearing in four separate ways;
  `.fullScreenAuxiliary` — not the window level — is what makes it show over fullscreen
  apps. `orderOut → orderFrontRegardless` re-registers it on the active Space.
- **Fn key watching**: `NSEvent.addGlobalMonitorForEvents(.flagsChanged)`, filter
  `keyCode == 63`. Requires the same Accessibility grant the paste path needs anyway —
  one permission covers both.
- **Hold-vs-tap**: start the mic on key-down *before* classifying; classify on key-up
  by elapsed time. Zero words lost.
- **Ad-hoc signing vs TCC**: every rebuild changes the code signature → macOS silently
  drops Microphone/Accessibility grants. Symptom: dictation "does nothing". See install
  step above. (A stable Developer ID certificate makes this go away.)
- **Whisper output needs sanitizing**: strip `<|…|>` special/timestamp tokens or they
  leak into transcripts.
- **Parakeet returns per-token timings, no segments** — readable transcript lines are
  built by grouping tokens on pauses (>0.6 s), long monologues (>8 s), or line width,
  and orphaned leading punctuation from pause-splits must be dropped.
- **A bare CLI can't reliably capture audio** — without an Info.plist there are no TCC
  usage strings and the mic prompt may hard-crash. `SmokeTest record` exists but the
  .app is the only trustworthy capture test.
- **Default-output-device changes** (AirPods connecting mid-meeting) can kill a system
  tap; a device-change listener logs `tap: default system output device CHANGED` so
  truncation is diagnosable.

---

## Verification & debugging

```bash
swift run SmokeTest check                       # pure logic: merger + store + formatter self-checks
swift run SmokeTest transcribe /tmp/test.aiff   # ASR end-to-end (add --whisper for the Best engine)
say -o /tmp/test.aiff "this is a test"          # make a known-good input

tail -f /tmp/aside.log                     # tagged diagnostic log
```

Log grep prefixes: `dictation:` `polish:` `mic:` `tap:` `asr:` `diarize:` `keymoment:`
`coordinator:` `launch:`.

| Symptom | First check |
|---|---|
| Fn does nothing | Accessibility grant (dropped after rebuild); `dictation:` in log |
| Text not inserted, stays on clipboard | Same — Accessibility |
| "Polishing…" but text unchanged | `polish:` log — Apple Intelligence off? |
| System track silent | `tap:` log; device-change line; System Audio Recording grant |
| Wrong/garbled words | Switch engine pref to Best; add dictionary rules |

---

## Future improvements

Roughly ordered by value-per-effort:

1. **Streaming dictation** — feed the mic straight into the streaming Parakeet manager
   (`parakeetEou160ms`, already used by live recap) so transcription happens *while you
   speak*; on release only the last partial finalizes. Cuts insert latency to
   near-zero. The biggest remaining UX gap.
2. **Per-app tone profiles** — detect the frontmost app at insert time (already
   captured for history) and vary the polish prompt: casual for Messages/Slack, formal
   for Mail, imperative/technical for terminals & IDEs.
3. **Voice command mode** — read the current selection via the Accessibility API, treat
   the dictation as an instruction ("make this shorter"), replace the selection with the
   LLM result. The FoundationModels plumbing already exists.
4. **Auto-learning dictionary** — learn proper nouns automatically. Scan
   dictation history for repeatedly-corrected or unusual capitalized tokens and suggest
   dictionary rules.
5. **Launch at login** — `SMAppService.mainApp.register()`, a few lines plus a prefs
   toggle.
6. **Host-time track alignment** — stamp both meeting tracks with `mach_absolute_time`
   instead of wall clock (drift measured ~0.2 s / 380 s; low priority).
7. **Calendar-aware session naming** — name sessions from the current EventKit event
   instead of "Session".
8. **Whisper-quiet mode** — input gain boost + VAD tuning for near-silent dictation.
9. **History window** — a real searchable dictation-history window instead of the
   menu-bar list; per-entry re-insert and "copy as markdown".
10. **Proper distribution** — Developer ID signing + notarization + Sparkle updates;
    removes the rebuild-kills-permissions problem for end users.
11. **Context-biased ASR** — inject dictionary terms as decoding hints (Parakeet
    supports keyword boosting in newer FluidAudio releases) instead of post-hoc regex.
12. **Cross-device** — this is Mac-only; could at least add an iOS share-sheet companion via the same FluidAudio models.

---

## Publishing your own fork

The repo is plain SPM — nothing machine-specific outside `~/Library`. To share on GitHub:

```bash
cd aside
git init -b main
git add .
git commit -m "feat: on-device dictation and meeting transcription for macOS"
gh repo create aside --public --source=. --push
```

What stays out of git (see `.gitignore`): `.build/` (SPM artifacts), `build/` (the
assembled .app), OS junk. Models are **not** vendored — users download them from
HuggingFace on first run automatically.

Then your install instructions for others are exactly the [Quick install](#quick-install)
above with your repo URL. Anyone on Apple Silicon + macOS 14.4 builds it in ~2 minutes
with stock Xcode command-line tools; there are no accounts, API keys, or servers.

**License note**: dependencies are Apache-2.0 (FluidAudio, WhisperKit) and MIT
(KeyboardShortcuts) — all fine for an open-source release; add a `LICENSE` file of your
choice before publishing.
