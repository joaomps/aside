import Foundation

/// One recorded meeting: two audio tracks + the rendered markdown, persisted as a folder.
public struct Session: Codable, Identifiable, Equatable {
    public var id: UUID
    public var title: String
    public var startedAt: Date
    public var endedAt: Date?
    public var micTrackName: String      // file names, relative to the session folder
    public var systemTrackName: String
    public var transcriptName: String
    public var keyMoments: [KeyMoment]
    public var speakers: [String]
    public var attendees: [String]?      // from the calendar event, when one matched

    public init(id: UUID = UUID(), title: String, startedAt: Date,
                endedAt: Date? = nil,
                micTrackName: String = "mic.caf",
                systemTrackName: String = "system.caf",
                transcriptName: String = "transcript.md",
                keyMoments: [KeyMoment] = [], speakers: [String] = []) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.micTrackName = micTrackName
        self.systemTrackName = systemTrackName
        self.transcriptName = transcriptName
        self.keyMoments = keyMoments
        self.speakers = speakers
    }

    public var durationSeconds: Double? {
        guard let endedAt else { return nil }
        return endedAt.timeIntervalSince(startedAt)
    }
}

/// A user-flagged "key moment" — captured live (Cmd-K), rendered inline at its timestamp.
public struct KeyMoment: Codable, Equatable {
    public var offsetSeconds: Double   // relative to the session start (t0)
    public var text: String
    public init(offsetSeconds: Double, text: String) {
        self.offsetSeconds = offsetSeconds
        self.text = text
    }
}

/// One line of transcript, decoupled from any ASR/diarization library so the merger and
/// renderer stay testable without the engine. FluidAudio results are mapped into this.
public struct TranscriptSegment: Codable, Equatable {
    public var offsetSeconds: Double   // start, relative to t0
    public var endSeconds: Double
    public var speaker: String         // "You", "Speaker 1", …
    public var text: String
    public init(offsetSeconds: Double, endSeconds: Double, speaker: String, text: String) {
        self.offsetSeconds = offsetSeconds
        self.endSeconds = endSeconds
        self.speaker = speaker
        self.text = text
    }
}

/// A raw diarization span (speaker identity over a time interval) before "Speaker N" mapping.
public struct SpeakerSpan: Equatable {
    public var rawSpeakerId: String
    public var start: Double
    public var end: Double
    public init(rawSpeakerId: String, start: Double, end: Double) {
        self.rawSpeakerId = rawSpeakerId
        self.start = start
        self.end = end
    }
}
