#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12,<3.14"
# dependencies = [
#   "numpy",
#   "sounddevice",
#   "parakeet-mlx",
#   "pyobjc-framework-ScreenCaptureKit",
#   "pyobjc-framework-CoreMedia",
# ]
# ///
"""Aside, terminal edition: record mic + system audio, transcribe on-device, summarize with claude.

  uv run scripts/aside-rec.py "Weekly sync"     # Ctrl+C to stop recording
  uv run scripts/aside-rec.py --mic-only         # no Screen Recording permission needed
  uv run scripts/aside-rec.py --from DIR         # re-process a session folder (mic.wav/system.wav)

System audio uses ScreenCaptureKit: the terminal app needs Screen Recording permission
(System Settings > Privacy & Security). Transcription runs locally (Parakeet v2 English, or v3 with --multilingual);
only the summary step sends the transcript to Claude via your own `claude` CLI login.
"""
import argparse, datetime as dt, difflib, json, signal, subprocess, tempfile, time, wave
from pathlib import Path

import numpy as np

RATE = 16_000
ASR_ENGLISH = "mlx-community/parakeet-tdt-0.6b-v2"  # English-only, best Parakeet WER on English
ASR_MULTILINGUAL = "mlx-community/parakeet-tdt-0.6b-v3"  # 25 languages incl. Portuguese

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

    def write(self, samples: np.ndarray):
        if self.first is None:
            self.first = time.time()
        self.w.writeframes((np.clip(samples, -1, 1) * 32767).astype("<i2").tobytes())

    def close(self):
        self.w.close()


def start_system_audio(track: Track):
    """ScreenCaptureKit audio-only stream (video throttled to 2x2 px @ 1 fps). Returns the stream."""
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
                track.write(np.frombuffer(bytes(data), dtype=np.float32))

    state: dict = {}

    def got_content(content, err):
        if err:
            state["error"] = f"ScreenCaptureKit: {err} (grant your terminal Screen Recording permission, or use --mic-only)"
            return
        filt = SCK.SCContentFilter.alloc().initWithDisplay_excludingWindows_(content.displays()[0], [])
        cfg = SCK.SCStreamConfiguration.alloc().init()
        cfg.setCapturesAudio_(True); cfg.setSampleRate_(RATE); cfg.setChannelCount_(1)
        cfg.setExcludesCurrentProcessAudio_(True)
        cfg.setWidth_(2); cfg.setHeight_(2); cfg.setMinimumFrameInterval_(CM.CMTimeMake(1, 1))
        stream = SCK.SCStream.alloc().initWithFilter_configuration_delegate_(filt, cfg, None)
        out = Output.alloc().init()
        stream.addStreamOutput_type_sampleHandlerQueue_error_(out, SCK.SCStreamOutputTypeAudio, None, None)
        stream.startCaptureWithCompletionHandler_(lambda e: e and state.__setitem__("error", f"ScreenCaptureKit start: {e}"))
        state["stream"], state["output"] = stream, out  # keep both alive

    SCK.SCShareableContent.getShareableContentWithCompletionHandler_(got_content)
    return state


def _stop(*_):
    raise KeyboardInterrupt


def record(session: Path, mic_only: bool):
    import sounddevice as sd
    from Foundation import NSDate, NSRunLoop

    mic = Track(session / "mic.wav")
    system = None if mic_only else Track(session / "system.wav")
    sys_state = start_system_audio(system) if system else {}
    stream = sd.InputStream(samplerate=RATE, channels=1, dtype="float32",
                            callback=lambda data, frames, t, status: mic.write(data[:, 0].copy()))
    stream.start()
    signal.signal(signal.SIGTERM, _stop)  # `kill` stops cleanly too, like Ctrl+C
    print(f"● recording {'mic' if mic_only else 'mic + system audio'} → {session}  (Ctrl+C to stop)")
    t0 = time.time()
    try:
        while True:  # ScreenCaptureKit callbacks need the main run loop pumped
            NSRunLoop.currentRunLoop().runUntilDate_(NSDate.dateWithTimeIntervalSinceNow_(0.25))
            if "error" in sys_state:
                raise SystemExit(sys_state["error"])
            print(f"\r  {dt.timedelta(seconds=int(time.time() - t0))}", end="", flush=True)
    except KeyboardInterrupt:
        print("\n■ stopped")
    finally:
        stream.stop(); stream.close(); mic.close()
        if system:
            if "stream" in sys_state:
                sys_state["stream"].stopCaptureWithCompletionHandler_(None)
            system.close()
    # seconds each track started after the earlier one, so timestamps line up
    starts = {k: t.first for k, t in (("mic", mic), ("system", system)) if t and t.first}
    base = min(starts.values(), default=0)
    (session / "offsets.json").write_text(json.dumps({k: v - base for k, v in starts.items()}))


def transcribe(session: Path, model_id: str) -> list[tuple[float, float, str, str]]:
    from parakeet_mlx import from_pretrained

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
        print(f"… transcribing {name} ({seconds / 60:.1f} min)")
        model = model or from_pretrained(model_id)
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


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("title", nargs="?", default="Meeting")
    ap.add_argument("--out", type=Path, default=Path.home() / "Documents" / "Aside", help="sessions folder (default ~/Documents/Aside)")
    ap.add_argument("--mic-only", action="store_true", help="skip system audio")
    ap.add_argument("--no-summary", action="store_true", help="transcript only, no claude call")
    ap.add_argument("--model", default="opus", help="claude model: opus | sonnet | haiku (default opus)")
    ap.add_argument("--multilingual", action="store_true", help="Parakeet v3 (25 languages) instead of English-only v2")
    ap.add_argument("--from", dest="src", type=Path, help="re-process an existing session folder")
    a = ap.parse_args()

    now = dt.datetime.now()
    if a.src:
        session = a.src
    else:
        session = a.out / f"{now:%Y-%m-%d %H%M} {a.title}"
        session.mkdir(parents=True, exist_ok=True)
        record(session, a.mic_only)

    segs = transcribe(session, ASR_MULTILINGUAL if a.multilingual else ASR_ENGLISH)
    if not segs:
        raise SystemExit("nothing transcribed (silent recording?)")
    title = a.title if not a.src else session.name
    transcript = render_transcript(segs)
    md = session / "transcript.md"
    header = f"# {title}\n\n_{now:%Y-%m-%d %H:%M}_\n\n"
    md.write_text(header + "## Transcript\n\n" + transcript + "\n")  # saved before the claude call
    print(f"✓ transcript → {md}")
    if a.no_summary:
        return
    summary = summarize(f"{title} ({now:%Y-%m-%d})", transcript, a.model)
    md.write_text(header + summary + "\n\n## Transcript\n\n" + transcript + "\n")
    print(f"✓ summary → {md}")


if __name__ == "__main__":
    main()
