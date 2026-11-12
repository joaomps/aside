import Foundation

/// On-disk session store: one folder per session under
/// ~/Library/Application Support/TraceClone/Sessions/. Plain folders + markdown ⇒
/// "Reveal in Finder" and "Copy transcript" are trivial; nothing proprietary.
public final class SessionStore {
    public let root: URL

    public init(root: URL? = nil) {
        self.root = root ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TraceClone/Sessions", isDirectory: true)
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
        let safe = s.title.replacingOccurrences(of: "/", with: "-")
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
