import Foundation

/// On-disk session store: one folder per session under
/// ~/Library/Application Support/Aside/Sessions/. Plain folders + markdown ⇒
/// "Reveal in Finder" and "Copy transcript" are trivial; nothing proprietary.
public final class SessionStore {
    public let root: URL

    public init(root: URL? = nil) {
        self.root = root ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Aside/Sessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
    }

    public func folder(for session: Session) -> URL {
        root.appendingPathComponent(folderName(for: session), isDirectory: true)
    }

    @discardableResult
    public func createFolder(for session: Session) throws -> URL {
        let dir = folder(for: session)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public func save(_ session: Session) throws {
        let dir = try createFolder(for: session)
        let data = try Self.encoder.encode(session)
        try data.write(to: dir.appendingPathComponent("meta.json"))
    }

    public func writeTranscript(_ markdown: String, for session: Session) throws {
        let dir = try createFolder(for: session)
        try Data(markdown.utf8).write(to: dir.appendingPathComponent(session.transcriptName))
    }

    /// Speaker label → voice embedding for one session, so its speakers can be named later.
    public func saveVoices(_ voices: [String: [Float]], for session: Session) throws {
        try JSONEncoder().encode(voices).write(to: folder(for: session).appendingPathComponent("voices.json"))
    }

    /// Rename a speaker in one session (transcript lines, roster, voices.json) and teach the
    /// speaker library that voice, so future meetings label it automatically.
    public func renameSpeaker(_ old: String, to new: String, in session: Session,
                              library: SpeakerLibrary = SpeakerLibrary()) throws -> Session {
        let dir = folder(for: session)
        let tURL = dir.appendingPathComponent(session.transcriptName)
        let md = try String(contentsOf: tURL, encoding: .utf8)
        try Data(md.replacingOccurrences(of: "] **\(old):** ", with: "] **\(new):** ").utf8).write(to: tURL)
        var s = session
        s.speakers = s.speakers.reduce(into: []) { acc, x in
            let y = x == old ? new : x
            if !acc.contains(y) { acc.append(y) }
        }
        try save(s)
        let vURL = dir.appendingPathComponent("voices.json")
        if var voices = try? JSONDecoder().decode([String: [Float]].self, from: Data(contentsOf: vURL)),
           let e = voices.removeValue(forKey: old) {
            if voices[new] == nil { voices[new] = e }
            try JSONEncoder().encode(voices).write(to: vURL)
            try library.remember(name: new, embedding: e)
        }
        return s
    }

    public func recentSessions(limit: Int = 50) -> [Session] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil) else { return [] }
        let sessions = entries.compactMap { dir -> Session? in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("meta.json")) else { return nil }
            return try? Self.decoder.decode(Session.self, from: data)
        }
        return Array(sessions.sorted { $0.startedAt > $1.startedAt }.prefix(limit))
    }

    private func folderName(for s: Session) -> String {
        let stamp = Self.stampFormatter.string(from: s.startedAt)
        let safe = String(s.title.replacingOccurrences(of: "/", with: "-").prefix(80)) // calendar titles can be long
        return "\(stamp)_\(safe)"
    }

    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        return f
    }()

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
