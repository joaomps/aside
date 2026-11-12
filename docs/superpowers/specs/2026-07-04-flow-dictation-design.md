# Flow dictation mode (Wispr Flow clone) — design + plan

Goal: make TraceClone behave like Wispr Flow (wisprflow.ai): system-wide push-to-talk
dictation that types polished text into any app. Fully on-device, reusing the existing
capture + ASR stack. Meeting recorder stays as-is.

## Wispr Flow behaviour being cloned
- Hold Fn (🌐) anywhere → speak → release → text appears at the cursor of the frontmost app.
- Quick-tap Fn → hands-free mode (keeps listening; tap again to finish + insert).
- AI cleanup: filler words removed, punctuation/casing (our ASR already punctuates).
- Personal dictionary (proper nouns / corrections).
- Bottom-center pill HUD with live waveform while listening.
- History of recent dictations; works in 100+ languages (Parakeet v3 multilingual).
- Alternate configurable hold-key; start/stop sounds.

## Architecture (all on-device)
Hotkey (FnKeyMonitor or KeyboardShortcuts `.dictate`) → DictationController
→ MicCapturer → temp .caf → SpeechTranscriber (existing fast/best pref)
→ DictationFormatter (fillers + dictionary + tidy) → TextInserter (pasteboard + synthetic ⌘V)
→ DictationHistory + HUD flash.

## Components
- `TraceCore/Transcription/DictationFormatter.swift` — pure text cleanup: strip fillers
  (um/uh/erm/hmm…), collapse whitespace, fix space-before-punctuation, apply dictionary
  rules (`misheard -> Replacement`, or a bare word to force casing), capitalize first
  letter. `selfCheck()` wired into `SmokeTest check`.
- `TraceCloneApp/Dictation/FnKeyMonitor.swift` — NSEvent global+local `.flagsChanged`
  monitors, keyCode 63. Hold vs tap decided by DictationController (0.35 s threshold).
- `TraceCloneApp/Dictation/TextInserter.swift` — snapshot pasteboard → set text →
  CGEvent ⌘V (`.cghidEventTap`) → restore pasteboard after 0.6 s. Needs Accessibility
  (prompted at launch); untrusted fallback = leave text on clipboard + flash notice.
- `TraceCloneApp/Dictation/DictationController.swift` — state machine
  idle → listening(handsFree) → transcribing → idle. Owns its own MicCapturer, caches
  engine per pref, preloads Parakeet at launch, ignores captures < 0.4 s.
- `TraceCloneApp/Dictation/DictationHUD.swift` — Wispr-style pill (280×38, bottom
  center, same nonactivating panel recipe as the note bar): waveform bars from mic RMS,
  status text while transcribing/downloading, 1 s result flash. Lifts above the meeting
  bar when both are visible.
- `TraceCloneApp/Dictation/DictationHistory.swift` — last 50 entries in
  `~/Library/Application Support/TraceClone/dictations.json`; surfaced in the menu bar
  ("Recent Dictations" → click copies).

## Edits
- `MicCapturer` — optional `onLevel` RMS callback (per tap buffer) for the waveform.
- `Shortcuts.swift` — `.dictate` name (no default; Fn is primary).
- `AppDelegate` — wire controller/HUD/monitor, prefs observer for the Fn toggle,
  Accessibility prompt at launch, engine preload.
- `Preferences` — Dictation section (Fn toggle, alternate key recorder, sounds toggle,
  dictionary editor). Window grows to 580.
- `StatusItemController` — dictation hint + Recent Dictations submenu.
- `SmokeTest check` — runs `DictationFormatter.selfCheck()`.

## Decisions / trade-offs
- Paste (⌘V) over per-char CGEvent typing: instant for long text; clipboard is
  snapshotted and restored so user data survives.
- Fn detection via NSEvent monitors (needs the same Accessibility grant the paste
  already requires) instead of Input Monitoring / event tap — simplest thing that works.
  User should set System Settings ▸ Keyboard ▸ "Press 🌐 key" to "Do Nothing".
- No cloud LLM rewrite pass (Wispr's "AI edits") — formatter covers fillers/casing;
  ASR engines already punctuate. Add an LLM pass later only if output reads poorly.
- Meeting features untouched; dictation is additive.

## Verification
- `swift run SmokeTest check` (formatter self-check).
- `swift build` + `scripts/build-app.sh`; manual: hold Fn in another app, speak, release,
  text appears; tap-tap hands-free; dictionary rule applies; clipboard restored.
  Grep `/tmp/traceclone.log` for `dictation:`.
