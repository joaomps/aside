#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = [
#   "numpy",
#   "sounddevice",
#   "parakeet-mlx",
#   "pyobjc-framework-ScreenCaptureKit",
#   "pyobjc-framework-CoreMedia",
#   "rumps",
# ]
# ///
"""Aside, terminal edition: record mic + system audio, transcribe on-device, summarize with claude.

  uv run scripts/aside-rec.py "Weekly sync"     # Ctrl+C to stop recording
  uv run scripts/aside-rec.py --from DIR         # re-process a session folder (mic.wav/system.wav)
  uv run scripts/aside-rec.py --menubar          # menu-bar icon with Start/Stop recording

System audio uses ScreenCaptureKit: the terminal app needs Screen Recording permission
(System Settings > Privacy & Security). Transcription runs locally (Parakeet v2, English);
only the summary step sends the transcript to Claude via your own `claude` CLI login.
"""
import argparse, datetime as dt, difflib, json, signal, subprocess, sys, tempfile, threading, time, wave
from pathlib import Path

import numpy as np

RATE = 16_000
CONFIG = Path(__file__).resolve().with_name("aside-rec.json")  # next to this script; git-ignored
DEFAULTS = {
    "out": str(Path.home() / "Documents" / "Aside"),  # notes folder
    "model": "opus",          # claude model for the summary: opus | sonnet | haiku
    "no_summary": False,      # transcript only, no claude call
}


def load_config() -> dict:
    try:
        saved = json.loads(CONFIG.read_text())
        return {k: saved.get(k, v) for k, v in DEFAULTS.items()}  # ignore unknown/old keys
    except FileNotFoundError:
        return dict(DEFAULTS)
    except json.JSONDecodeError as e:
        raise SystemExit(f"{CONFIG}: invalid JSON ({e}); fix or delete it")


def save_config(a):
    CONFIG.parent.mkdir(parents=True, exist_ok=True)
    CONFIG.write_text(json.dumps({k: str(getattr(a, k)) if k == "out" else getattr(a, k) for k in DEFAULTS}, indent=2) + "\n")
ASR_MODEL = "mlx-community/parakeet-tdt-0.6b-v2"  # English-only, best Parakeet WER on English

# Same prompt + schema as the app's MeetingSummarizer, so both produce the same notes.
SYSTEM_PROMPT = (
    'You are a concise meeting-notes assistant. Write the output in the same language as the transcript (it may be Portuguese or English). '
    'Transcript lines look like "[HH:MM:SS] **Speaker:** text"; "You" is the app user. '
    'Give a 3-6 sentence overview, the decisions made, and action items. Only include action items that were actually stated or clearly agreed. '
    'owner = the speaker label or name mentioned, otherwise null. due = "YYYY-MM-DD" only if a date or deadline was said; resolve relative dates against the meeting date if the title contains one, otherwise null. '
    'Respond with JSON only.'
)
SCHEMA = {
    "type": "object",
    "properties": {
        "summary": {"type": "string"},
        "decisions": {"type": "array", "items": {"type": "string"}},
        "actionItems": {"type": "array", "items": {
            "type": "object",
            "properties": {"text": {"type": "string"}, "owner": {"type": ["string", "null"]}, "due": {"type": ["string", "null"]}},
            "required": ["text", "owner", "due"], "additionalProperties": False,
        }},
    },
    "required": ["summary", "decisions", "actionItems"], "additionalProperties": False,
}


class Track:
    """16 kHz mono int16 WAV written as audio arrives, so a crash keeps what was recorded."""

    def __init__(self, path: Path):
        self.w = wave.open(str(path), "wb")
        self.w.setnchannels(1); self.w.setsampwidth(2); self.w.setframerate(RATE)
        self.first: float | None = None  # wall time of the first sample, to align the two tracks
        self.last: float | None = None  # wall time of the latest audio, to notice a dead device
        self.frames = 0
        self.lock = threading.Lock()  # audio callbacks can still fire while stop() closes the file
        self.closed = False

    def write(self, samples: np.ndarray):
        with self.lock:
            if self.closed:
                return
            if self.first is None:
                self.first = time.time()
            self.w.writeframes((np.clip(samples, -1, 1) * 32767).astype("<i2").tobytes())
            self.frames += len(samples)
            self.last = time.time()

    def pad(self):
        """Fill the gap left by a device switch with silence, so later timestamps stay right."""
        with self.lock:
            if self.closed or self.first is None:
                return
            missing = int((time.time() - self.first) * RATE) - self.frames
            if missing > 0:
                self.w.writeframes(bytes(2 * missing))
                self.frames += missing
            self.last = time.time()

    def close(self):
        with self.lock:
            if not self.closed:
                self.closed = True
                self.w.close()


_OUTPUT_CLS = None


def _output_class():
    """ObjC classes can be registered only once per process, so build it on first use and reuse."""
    global _OUTPUT_CLS
    if _OUTPUT_CLS is None:
        import objc
        import CoreMedia as CM
        import ScreenCaptureKit as SCK
        from Foundation import NSObject

        class Output(NSObject, protocols=[objc.protocolNamed("SCStreamOutput")]):
            def stream_didOutputSampleBuffer_ofType_(self, stream, sbuf, kind):
                if kind != SCK.SCStreamOutputTypeAudio:
                    return
                block = CM.CMSampleBufferGetDataBuffer(sbuf)
                status, data = CM.CMBlockBufferCopyDataBytes(block, 0, CM.CMBlockBufferGetDataLength(block), None)
                if status == 0:
                    self.track.write(np.frombuffer(bytes(data), dtype=np.float32))

        _OUTPUT_CLS = Output
    return _OUTPUT_CLS


def start_system_audio(track: Track):
    """ScreenCaptureKit audio-only stream (video throttled to 2x2 px @ 1 fps). Returns the stream."""
    import CoreMedia as CM
    import ScreenCaptureKit as SCK

    Output = _output_class()
    state: dict = {}

    def got_content(content, err):
        if err:
            state["error"] = f"ScreenCaptureKit: {err} (grant your terminal Screen Recording permission)"
            return
        filt = SCK.SCContentFilter.alloc().initWithDisplay_excludingWindows_(content.displays()[0], [])
        cfg = SCK.SCStreamConfiguration.alloc().init()
        cfg.setCapturesAudio_(True); cfg.setSampleRate_(RATE); cfg.setChannelCount_(1)
        cfg.setExcludesCurrentProcessAudio_(True)
        cfg.setWidth_(2); cfg.setHeight_(2); cfg.setMinimumFrameInterval_(CM.CMTimeMake(1, 1))
        stream = SCK.SCStream.alloc().initWithFilter_configuration_delegate_(filt, cfg, None)
        out = Output.alloc().init()
        out.track = track
        stream.addStreamOutput_type_sampleHandlerQueue_error_(out, SCK.SCStreamOutputTypeAudio, None, None)
        stream.startCaptureWithCompletionHandler_(lambda e: e and state.__setitem__("error", f"ScreenCaptureKit start: {e}"))
        state["stream"], state["output"] = stream, out  # keep both alive

    SCK.SCShareableContent.getShareableContentWithCompletionHandler_(got_content)
    return state


def _stop(*_):
    raise KeyboardInterrupt


class Recorder:
    """Mic + (optionally) system audio into session/mic.wav and session/system.wav.
    Needs the main run loop running (CLI pumps it; the menu-bar app has one)."""

    def __init__(self, session: Path):
        import sounddevice as sd

        self.sd = sd
        self.session = session
        self.mic = Track(session / "mic.wav")
        self.system = Track(session / "system.wav")
        self.sys_state = start_system_audio(self.system)
        self.start_mic()
        self.t0 = time.time()
        self.stopped = False
        self.restarts: dict[str, threading.Thread] = {}

    def start_mic(self):
        self.stream = self.sd.InputStream(samplerate=RATE, channels=1, dtype="float32",
                                          callback=lambda data, frames, t, status: self.mic.write(data[:, 0].copy()))
        self.stream.start()

    def restart_mic(self):
        old = self.stream
        try:
            old.abort(); old.close()
        except Exception:
            pass
        self.sd._terminate(); self.sd._initialize()  # re-read devices so the new default input is used
        self.mic.pad()
        self.start_mic()

    def restart_system(self):
        if "stream" in self.sys_state:
            self.sys_state["stream"].stopCaptureWithCompletionHandler_(None)
        self.system.pad()
        self.sys_state = start_system_audio(self.system)

    def check(self):
        """Call about once a second. Both streams deliver audio nonstop (silence included), so a
        track with nothing for 2 s lost its device (e.g. AirPods connected): restart it on the
        new default device, in a thread because PortAudio/ScreenCaptureKit calls can hang."""
        now = time.time()
        if self.stopped or now - self.t0 < 3:
            return
        tracks = [("mic", self.mic, self.restart_mic)]
        if not self.error:  # no permission: nothing will ever arrive, so don't retry forever
            tracks.append(("system", self.system, self.restart_system))
        for name, track, restart in tracks:
            busy = self.restarts.get(name)
            if now - (track.last or self.t0) > 2 and not (busy and busy.is_alive()):
                print(f"{name} audio stopped (device change?), restarting", file=sys.stderr, flush=True)
                track.last = now  # give the new stream time to deliver
                self.restarts[name] = threading.Thread(target=restart, daemon=True)
                self.restarts[name].start()

    @property
    def error(self) -> str | None:
        return self.sys_state.get("error")

    def stop(self):
        self.stopped = True

        def halt():
            if "stream" in self.sys_state:
                self.sys_state["stream"].stopCaptureWithCompletionHandler_(None)
            self.stream.stop(); self.stream.close()

        # After an audio device change, stopping the streams can hang forever: give up after 3 s
        # and close the files anyway, so the recording is kept and gets transcribed.
        t = threading.Thread(target=halt, daemon=True)
        t.start(); t.join(3)
        self.mic.close(); self.system.close()
        # seconds each track started after the earlier one, so timestamps line up
        starts = {k: t.first for k, t in (("mic", self.mic), ("system", self.system)) if t and t.first}
        base = min(starts.values(), default=0)
        (self.session / "offsets.json").write_text(json.dumps({k: v - base for k, v in starts.items()}))


def record(session: Path):
    from Foundation import NSDate, NSRunLoop

    rec = Recorder(session)
    signal.signal(signal.SIGTERM, _stop)  # `kill` stops cleanly too, like Ctrl+C
    print(f"● recording mic + system audio → {session}  (Ctrl+C to stop)")
    try:
        while True:  # ScreenCaptureKit callbacks need the main run loop pumped
            NSRunLoop.currentRunLoop().runUntilDate_(NSDate.dateWithTimeIntervalSinceNow_(0.25))
            if rec.error:
                raise SystemExit(rec.error)
            rec.check()
            print(f"\r  {dt.timedelta(seconds=int(time.time() - rec.t0))}", end="", flush=True)
    except KeyboardInterrupt:
        print("\n■ stopped")
    finally:
        rec.stop()


def transcribe(session: Path, model_id: str, say=print) -> list[tuple[float, float, str, str]]:
    import mlx.core as mx
    import parakeet_mlx.parakeet as pk
    from parakeet_mlx import from_pretrained

    def read_wav(path, sampling_rate, dtype=None):
        # Our WAVs are already 16 kHz mono int16 (what parakeet's ffmpeg call produces), so read
        # them directly: no ffmpeg needed on the machine.
        with wave.open(str(path)) as w:
            assert w.getframerate() == sampling_rate and w.getnchannels() == 1 and w.getsampwidth() == 2, path
            pcm = np.frombuffer(w.readframes(w.getnframes()), np.int16)
        return mx.array(pcm).astype(mx.float32) / 32768.0

    pk.load_audio = read_wav  # Model.transcribe() looks up load_audio in this module

    offsets = json.loads((session / "offsets.json").read_text()) if (session / "offsets.json").exists() else {}
    model = None
    segs = []
    for name, speaker in (("mic", "You"), ("system", "Them")):
        path = session / f"{name}.wav"
        if not path.exists():
            continue
        with wave.open(str(path)) as w:
            seconds = w.getnframes() / RATE
        if seconds < 0.5:
            continue
        if model is None:
            from huggingface_hub import try_to_load_from_cache
            cached = isinstance(try_to_load_from_cache(model_id, "model.safetensors"), str)
            say("… loading model" if cached else "… downloading model (first run, about 1-2 GB)")
            model = from_pretrained(model_id)
        say(f"… transcribing {name} ({seconds / 60:.1f} min)")
        result = model.transcribe(path, chunk_duration=120 if seconds > 150 else None)
        off = offsets.get(name, 0.0)
        segs += [(s.start + off, s.end + off, speaker, s.text.strip()) for s in result.sentences if s.text.strip()]
    return drop_echo(sorted(segs))


def drop_echo(segs):
    """Without headphones the mic hears the other side: drop a 'You' line that repeats a
    'Them' line spoken at the same time."""
    them = [s for s in segs if s[2] == "Them"]

    def echoed(s):
        return any(t[0] - 2 <= s[0] <= t[1] + 2 and
                   difflib.SequenceMatcher(None, s[3].lower(), t[3].lower()).ratio() > 0.6 for t in them)

    return [s for s in segs if s[2] != "You" or not echoed(s)]


def render_transcript(segs) -> str:
    return "\n\n".join(f"[{int(a) // 3600:02}:{int(a) % 3600 // 60:02}:{int(a) % 60:02}] **{who}:** {text}" for a, _, who, text in segs)


def summarize(title: str, transcript: str, model: str) -> str:
    """Same call as the app: claude -p with no tools/plugins, structured JSON out."""
    args = ["claude", "-p", "--safe-mode", "--tools", "", "--no-session-persistence",
            "--output-format", "json", "--model", model,
            "--system-prompt", SYSTEM_PROMPT, "--json-schema", json.dumps(SCHEMA)]
    print(f"… summarizing with claude ({model})")
    try:
        p = subprocess.run(args, input=f"Meeting title: {title}\n\nTranscript:\n{transcript}",
                           capture_output=True, text=True, timeout=900, cwd=tempfile.gettempdir())
    except FileNotFoundError:
        raise SystemExit("claude CLI not found — install Claude Code and run `claude` once to log in")
    try:
        root = json.loads(p.stdout)
    except json.JSONDecodeError:
        raise SystemExit(f"claude CLI exit {p.returncode}: {(p.stdout or p.stderr)[:300]}")
    if root.get("is_error"):
        raise SystemExit(f"claude CLI: {str(root.get('result'))[:300]}")
    res = root.get("structured_output") or json.loads(root["result"].strip().removeprefix("```json").removesuffix("```"))
    items = []
    for a in res["actionItems"]:
        extra = ", ".join(x for x in (a.get("owner"), a.get("due") and f"due {a['due']}") if x)
        items.append(f"- [ ] {a['text']}" + (f" ({extra})" if extra else ""))
    return (f"## Summary\n\n{res['summary']}\n\n## Decisions\n\n"
            + ("\n".join(f"- {d}" for d in res["decisions"]) or "- None")
            + "\n\n## Action Items\n\n" + ("\n".join(items) or "- None"))


def process(session: Path, title: str, when: dt.datetime, a, say=print) -> Path:
    """Transcribe a recorded session, write transcript.md, then add the claude summary."""
    segs = transcribe(session, ASR_MODEL, say)
    if not segs:
        raise SystemExit("nothing transcribed (silent recording?)")
    transcript = render_transcript(segs)
    md = session / "transcript.md"
    header = f"# {title}\n\n_{when:%Y-%m-%d %H:%M}_\n\n"
    md.write_text(header + "## Transcript\n\n" + transcript + "\n")  # saved before the claude call
    say(f"✓ transcript → {md}")
    if not a.no_summary:
        say("… summarizing")
        summary = summarize(f"{title} ({when:%Y-%m-%d})", transcript, a.model)
        md.write_text(header + summary + "\n\n## Transcript\n\n" + transcript + "\n")
        say(f"✓ summary → {md}")
    return md


def menubar(a):
    """Menu-bar icon: Start/Stop recording; transcription + summary run in a worker thread."""
    import subprocess as sp
    import threading

    import rumps
    from AppKit import NSApplication

    def alert(title, msg):
        """Modal alert brought to the front: a menu-bar-only app's alert opens behind other windows
        otherwise, and the hidden modal freezes the icon and menu until it is dismissed."""
        print(f"{title}: {msg}", file=sys.stderr, flush=True)
        NSApplication.sharedApplication().activateIgnoringOtherApps_(True)
        rumps.alert(title, msg)

    class App(rumps.App):
        def __init__(self):
            super().__init__("Aside", title="🎙", quit_button="Quit")
            self.toggle = rumps.MenuItem("Start recording", callback=self.on_toggle)
            self.last = rumps.MenuItem("Open last notes", callback=None)
            self.menu = [self.toggle, None, self.last, rumps.MenuItem("Open notes folder", callback=self.on_folder),
                         self.settings_menu(), None]
            self.rec = None
            self.worker = None
            self.status = None  # "…" / "✓" / "⚠", set by the worker thread, shown by tick() on the main thread
            self.error = None
            self.last_md = None
            rumps.Timer(self.tick, 1).start()

        def on_toggle(self, _):
            if self.rec:
                self.stop()
                return
            if self.worker and self.worker.is_alive():
                alert("Aside", "Still processing the previous meeting, try again in a moment.")
                return
            title = self.ask_title()
            if title is None:
                return
            when = dt.datetime.now()
            session = a.out / f"{when:%Y-%m-%d %H%M} {title}"
            session.mkdir(parents=True, exist_ok=True)
            try:
                self.rec = Recorder(session)
            except Exception as e:  # e.g. no mic permission
                alert("Aside: could not start recording", str(e))
                return
            self.rec_meta = (title, when)
            self.toggle.title = "Stop recording"

        def ask_title(self):
            w = rumps.Window("Meeting title", "Aside", default_text="Meeting", ok="Record", cancel="Cancel",
                             dimensions=(260, 22))
            NSApplication.sharedApplication().activateIgnoringOtherApps_(True)  # bring the prompt to front
            r = w.run()
            return (r.text.strip() or "Meeting").replace("/", "-") if r.clicked else None

        def stop(self):
            rec, (title, when) = self.rec, self.rec_meta
            self.rec = None
            rec.stop()
            self.toggle.title = "Start recording"
            self.status = "…"
            self.title = "🎙 …"
            if rec.error:  # mic was still recorded; say why system audio is missing
                alert("Aside: system audio was not recorded", rec.error + "\n\nThe mic recording is being transcribed.")
            self.worker = threading.Thread(target=self.work, args=(rec.session, title, when))
            self.worker.start()

        def work(self, session, title, when):
            try:
                self.last_md = process(session, title, when, a, say=self.step)
                self.status = "✓"
            except BaseException as e:  # SystemExit from summarize/transcribe: keep the app alive
                self.error, self.status = str(e), "⚠"

        def step(self, msg):
            """process() progress ("… transcribing mic (3.0 min)") → short icon text."""
            if msg.startswith("…"):
                text = msg.lstrip("… ").split(" (")[0]
                self.status = "⬇ model" if text == "downloading model" else text

        # Settings: each change applies to the next recording and is saved to CONFIG.
        def settings_menu(self):
            menu = rumps.MenuItem("Settings")
            self.model_items = {m: rumps.MenuItem(f"Claude {m}", callback=self.on_model) for m in ("opus", "sonnet", "haiku")}
            self.summary_item = rumps.MenuItem("Summarize with Claude", callback=self.on_summary)
            self.folder_item = rumps.MenuItem("", callback=self.on_choose_folder)
            for item in (*self.model_items.values(), None, self.summary_item, None, self.folder_item,
                         rumps.MenuItem("Edit settings file", callback=self.on_edit_config)):
                menu.add(item if item is not None else rumps.separator)
            self.sync_settings()
            return menu

        def sync_settings(self):
            for m, item in self.model_items.items():
                item.state = int(a.model == m)
            self.summary_item.state = int(not a.no_summary)
            self.folder_item.title = f"Notes folder: {str(a.out).replace(str(Path.home()), '~')}…"

        def changed(self):
            self.sync_settings()
            save_config(a)

        def on_model(self, item):
            a.model = item.title.split()[-1]
            self.changed()

        def on_summary(self, _):
            a.no_summary = not a.no_summary
            self.changed()

        def on_choose_folder(self, _):
            from AppKit import NSOpenPanel
            panel = NSOpenPanel.openPanel()
            panel.setCanChooseDirectories_(True); panel.setCanChooseFiles_(False); panel.setCanCreateDirectories_(True)
            panel.setPrompt_("Use this folder")
            NSApplication.sharedApplication().activateIgnoringOtherApps_(True)
            if panel.runModal() == 1:  # NSModalResponseOK
                a.out = Path(panel.URL().path())
                self.changed()

        def on_edit_config(self, _):
            save_config(a)  # make sure the file exists
            sp.run(["open", "-t", str(CONFIG)])
            alert("Aside", "Restart the menu-bar app after editing the file by hand.")

        def tick(self, _):
            if self.rec:
                self.rec.check()
                # system-audio failure: keep recording the mic, explain on Stop (no modal mid-meeting)
                s = int(time.time() - self.rec.t0)
                self.title = f"● {s // 60:02}:{s % 60:02}" + (" mic only" if self.rec.error else "")
                return
            self.title = "🎙" + (f" {self.status}" if self.status else "")
            if self.error:
                err, self.error = self.error, None
                alert("Aside: processing failed", err + "\n\nAudio is kept; retry with --from.")
            self.last.set_callback(self.on_last if self.last_md else None)

        def on_last(self, _):
            sp.run(["open", str(self.last_md)])
            self.title, self.status = "🎙", None

        def on_folder(self, _):
            a.out.mkdir(parents=True, exist_ok=True)
            sp.run(["open", str(a.out)])

    NSApplication.sharedApplication().setActivationPolicy_(1)  # accessory: menu bar only, no Dock icon
    App().run()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
                                 epilog=f"Defaults come from {CONFIG} (the menu-bar Settings menu writes it); flags override it.")
    ap.add_argument("title", nargs="?", default="Meeting")
    ap.add_argument("--out", type=Path, default=None, help="notes folder (default ~/Documents/Aside)")
    ap.add_argument("--no-summary", action="store_true", default=None, help="transcript only, no claude call")
    ap.add_argument("--model", default=None, help="claude model: opus | sonnet | haiku (default opus)")
    ap.add_argument("--from", dest="src", type=Path, help="re-process an existing session folder")
    ap.add_argument("--menubar", action="store_true", help="run as a menu-bar icon with Start/Stop")
    a = ap.parse_args()
    for k, v in load_config().items():
        if getattr(a, k) is None:
            setattr(a, k, v)
    a.out = Path(a.out).expanduser()

    if a.menubar:
        return menubar(a)
    now = dt.datetime.now()
    if a.src:
        return process(a.src, a.src.name, now, a)
    session = a.out / f"{now:%Y-%m-%d %H%M} {a.title}"
    session.mkdir(parents=True, exist_ok=True)
    record(session)
    process(session, a.title, now, a)


if __name__ == "__main__":
    main()
