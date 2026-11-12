import Foundation

/// Pure transcript logic — no audio/ML dependency, so it is unit-testable on its own:
///   1. assign diarization "Speaker N" labels to ASR segments by max temporal overlap,
///   2. interleave both tracks + key moments in time order,
///   3. render the markdown deliverable.
public enum TranscriptMerger {

    // MARK: Speaker assignment

    /// Assign each ASR segment the diarization speaker with the greatest time overlap,
    /// then relabel raw ids → "Speaker 1/2/…" in first-appearance order. `names` maps raw ids
    /// recognised from the speaker library to a person's name (those skip the numbering).
    /// Mic segments are passed through untouched (already "You"). `labels` = raw id → label.
    public static func assignSpeakers(systemSegments: [TranscriptSegment], spans: [SpeakerSpan],
                                      names: [String: String] = [:])
        -> (segments: [TranscriptSegment], labels: [String: String]) {
        guard !spans.isEmpty else { return (systemSegments, [:]) }

        var labelForRaw: [String: String] = [:]
        var nextSpeaker = 1

        let segments = systemSegments.map { seg in
            // Max-overlap span for this segment.
            var bestRaw: String?
            var bestOverlap = 0.0
            for span in spans {
                let overlap = min(seg.endSeconds, span.end) - max(seg.offsetSeconds, span.start)
                if overlap > bestOverlap {
                    bestOverlap = overlap
                    bestRaw = span.rawSpeakerId
                }
            }
            guard let raw = bestRaw else { return seg }
            let label: String
            if let existing = labelForRaw[raw] {
                label = existing
            } else if let name = names[raw] {
                label = name
                labelForRaw[raw] = name
            } else {
                label = "Speaker \(nextSpeaker)"
                labelForRaw[raw] = label
                nextSpeaker += 1
            }
            var out = seg
            out.speaker = label
            return out
        }
        return (segments, labelForRaw)
    }

    /// Distinct speaker labels in first-appearance order (for Session.speakers).
    public static func speakerRoster(_ segments: [TranscriptSegment]) -> [String] {
        var seen = Set<String>()
        var roster: [String] = []
        for s in segments where !seen.contains(s.speaker) {
            seen.insert(s.speaker)
            roster.append(s.speaker)
        }
        return roster
    }

    // MARK: Markdown rendering

    public static func render(title: String,
                              startedAt: Date,
                              segments: [TranscriptSegment],
                              keyMoments: [KeyMoment]) -> String {
        let sorted = segments.sorted { $0.offsetSeconds < $1.offsetSeconds }
        // Key moments become pseudo-events sorted into the same timeline.
        enum Event { case line(TranscriptSegment); case moment(KeyMoment) }
        var events: [(Double, Event)] = sorted.map { ($0.offsetSeconds, .line($0)) }
        events += keyMoments.map { ($0.offsetSeconds, .moment($0)) }
        // Stable sort: at equal offsets, the key moment renders after the line it follows.
        events.sort { a, b in
            if a.0 != b.0 { return a.0 < b.0 }
            if case .line = a.1, case .moment = b.1 { return true }
            return false
        }

        var out = "# \(title) — \(Self.dateFormatter.string(from: startedAt))\n\n"
        for (_, event) in events {
            switch event {
            case .line(let s):
                out += "[\(timecode(s.offsetSeconds))] **\(s.speaker):** \(s.text)\n"
            case .moment(let m):
                out += "\n> ⭐ **[\(timecode(m.offsetSeconds))] Key moment:** \(m.text)\n\n"
            }
        }
        return out
    }

    // MARK: Formatting

    public static func timecode(_ seconds: Double) -> String {
        let total = Int(seconds.rounded(.down))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    // MARK: Self-check (ponytail: one runnable check for the non-trivial logic)

    /// Asserts overlap-assignment, Speaker-N mapping, and key-moment placement. Returns true.
    @discardableResult
    public static func selfCheck() -> Bool {
        // Two raw speakers "A" then "B"; first appearance order must map A→Speaker 1, B→Speaker 2.
        let sys = [
            TranscriptSegment(offsetSeconds: 0, endSeconds: 5, speaker: "Them", text: "hello"),
            TranscriptSegment(offsetSeconds: 6, endSeconds: 9, speaker: "Them", text: "hi back"),
            TranscriptSegment(offsetSeconds: 10, endSeconds: 14, speaker: "Them", text: "go on"),
        ]
        let spans = [
            SpeakerSpan(rawSpeakerId: "A", start: 0, end: 5.5),
            SpeakerSpan(rawSpeakerId: "B", start: 5.5, end: 9.5),
            SpeakerSpan(rawSpeakerId: "A", start: 9.5, end: 15),
        ]
        let assigned = assignSpeakers(systemSegments: sys, spans: spans).segments
        let named = assignSpeakers(systemSegments: sys, spans: spans, names: ["B": "Ana"])
        assert(named.segments.map(\.speaker) == ["Speaker 1", "Ana", "Speaker 1"], "known name skips numbering")
        assert(named.labels == ["A": "Speaker 1", "B": "Ana"], "raw → label map")
        assert(assigned[0].speaker == "Speaker 1", "first raw speaker → Speaker 1")
        assert(assigned[1].speaker == "Speaker 2", "second raw speaker → Speaker 2")
        assert(assigned[2].speaker == "Speaker 1", "reused raw speaker keeps Speaker 1")

        // Key moment at t=7 must land between the t=6 line and the t=10 line.
        let md = render(title: "Test", startedAt: Date(timeIntervalSince1970: 0),
                        segments: assigned + [TranscriptSegment(offsetSeconds: 3, endSeconds: 4, speaker: "You", text: "morning")],
                        keyMoments: [KeyMoment(offsetSeconds: 7, text: "decision made")])
        let idxMoment = md.range(of: "Key moment")!.lowerBound
        let idxBefore = md.range(of: "hi back")!.lowerBound   // t=6
        let idxAfter = md.range(of: "go on")!.lowerBound       // t=10
        assert(idxBefore < idxMoment && idxMoment < idxAfter, "key moment placed at correct timestamp")
        assert(md.contains("[00:00:07]"), "timecode formatted")
        assert(speakerRoster(assigned) == ["Speaker 1", "Speaker 2"], "roster in first-appearance order")
        return true
    }
}
