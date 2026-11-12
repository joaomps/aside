import Foundation

/// Writes a finished meeting as a note (`YYYY-MM-DD <title>.md`) into a chosen folder — any folder
/// of any Obsidian vault (or none: it's plain markdown).
/// Re-exporting the same session overwrites its note; notes the user wrote themselves are never touched.
public struct ObsidianExporter: Sendable {
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    /// The vault holding `url`: nearest ancestor with a `.obsidian` folder.
    public static func vault(containing url: URL) -> URL? {
        var dir = url.standardizedFileURL
        while dir.path != "/" {
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent(".obsidian").path) { return dir }
            dir.deleteLastPathComponent()
        }
        return nil
    }

    /// `obsidian://open?path=…` opens the note in whichever vault holds it.
    public static func openURL(for note: URL) -> URL {
        var c = URLComponents()
        c.scheme = "obsidian"; c.host = "open"
        c.queryItems = [URLQueryItem(name: "path", value: note.path)]
        return c.url!
    }

    /// Writes/updates the note and returns its URL.
    public func export(sessionID: String, title: String, startedAt: Date, durationSeconds: TimeInterval?,
                       attendees: [String], summaryMarkdown: String?, transcriptMarkdown: String) throws -> URL {
        let dir = directory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let base = String(Self.noteFileName(date: startedAt, title: title).dropLast(3))
        var target: URL?
        var created = Self.day(startedAt)
        for n in 1...999 {
            let url = dir.appendingPathComponent(n == 1 ? "\(base).md" : "\(base) \(n).md")
            guard FileManager.default.fileExists(atPath: url.path) else { target = url; break }
            let fm = Self.frontmatter(of: url)
            if fm["aside-session"] == sessionID {
                if let old = fm["created"], !old.isEmpty { created = old }
                target = url
                break
            }
        }
        guard let url = target else { throw AsideError("no free note name for \(base) in \(dir.path)") }

        var lines = ["---", "type: meeting", "created: \(created)", "modified: \(Self.day(Date()))",
                     "attendees: [\(attendees.map(Self.yamlScalar).joined(separator: ", "))]",
                     "tags: [meeting]", "source: aside", "aside-session: \(Self.yamlScalar(sessionID))"]
        if let d = durationSeconds, d > 0 { lines.append("duration: \(max(1, Int((d / 60).rounded())))m") }
        lines.append("---")

        let summary = summaryMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let middle = summary.isEmpty ? "## Decisions\n- \n\n## Action Items\n- " : summary
        let note = lines.joined(separator: "\n") + "\n\n" + middle + "\n\n## Transcript\n\n"
            + Self.stripH1(transcriptMarkdown) + "\n"
        try note.write(to: url, atomically: true, encoding: .utf8)
        DebugLog.log("obsidian: wrote \(url.path)")
        return url
    }

    /// "2026-08-11 Weekly sync.md"; strips characters illegal in Obsidian/macOS names.
    public static func noteFileName(date: Date, title: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|#^[]").union(.controlCharacters).union(.newlines)
        var clean = title.unicodeScalars.map { illegal.contains($0) ? " " : Character($0) }
            .map(String.init).joined()
        clean = clean.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        clean = String(clean.prefix(80)).trimmingCharacters(in: CharacterSet(charactersIn: " .")).trimmingCharacters(in: .whitespaces)
        return "\(day(date)) \(clean.isEmpty ? "Meeting" : clean).md"
    }

    // MARK: helpers

    private static func day(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    /// Plain scalar when clearly safe, otherwise a double-quoted one.
    static func yamlScalar(_ s: String) -> String {
        let safeChars = s.allSatisfy { $0.isLetter || $0.isNumber || $0 == " " || $0 == "." || $0 == "_" || $0 == "-" }
        let reserved: Set<String> = ["true", "false", "yes", "no", "on", "off", "null", "~", "y", "n"]
        let plain = safeChars && !s.isEmpty && s == s.trimmingCharacters(in: .whitespaces)
            && !(s.first == "-" || s.first == ".") && !reserved.contains(s.lowercased()) && Double(s) == nil
        if plain { return s }
        let esc = s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
        return "\"\(esc)\""
    }

    private static func unquote(_ v: String) -> String {
        let t = v.trimmingCharacters(in: .whitespaces)
        guard t.count >= 2, t.hasPrefix("\""), t.hasSuffix("\"") else { return t }
        return String(t.dropFirst().dropLast())
            .replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
    }

    /// Top-level `key: value` pairs of the leading `---` block (empty when absent/unreadable).
    private static func frontmatter(of url: URL) -> [String: String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        let lines = text.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return [:] }
        var out: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.trimmingCharacters(in: .whitespaces) == "---" { break }
            guard let colon = line.firstIndex(of: ":"), !line.hasPrefix(" ") else { continue }
            out[String(line[..<colon])] = unquote(String(line[line.index(after: colon)...]))
        }
        return out
    }

    private static func stripH1(_ md: String) -> String {
        var lines = md.components(separatedBy: "\n")
        if let i = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
           lines[i].hasPrefix("# ") {
            lines.removeSubrange(0...i)
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: self check

    public static func selfCheck() {
        func check(_ ok: Bool, _ msg: String) { if !ok { fatalError("ObsidianExporter selfCheck failed: \(msg)") } }
        let date = Date(timeIntervalSince1970: 1_786_000_000)
        let d = day(date)
        check(noteFileName(date: date, title: "A/B: c*d?  \"e\" <f>|g #h ^i [j]\n").hasSuffix(" A B c d e f g h i j.md"), "sanitize")
        check(noteFileName(date: date, title: " /: ") == "\(d) Meeting.md", "fallback")
        check(noteFileName(date: date, title: String(repeating: "x", count: 200)).count == d.count + 1 + 80 + 3, "cap")
        check(yamlScalar("Ana") == "Ana" && yamlScalar("Ana Silva") == "Ana Silva", "plain")
        check(yamlScalar("Doe, Jo") == "\"Doe, Jo\"" && yamlScalar("a\"b") == "\"a\\\"b\"" && yamlScalar("x: y") == "\"x: y\"", "quote")
        check(yamlScalar("yes") == "\"yes\"" && yamlScalar("") == "\"\"", "reserved")

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("obsidian-check-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let ex = ObsidianExporter(directory: tmp.appendingPathComponent("meetings"))
        func run(_ id: String, _ transcript: String = "# T\n\n[00:00:01] **You:** hi", summary: String? = nil) throws -> URL {
            try ex.export(sessionID: id, title: "Sync", startedAt: date, durationSeconds: 1500,
                          attendees: ["Ana", "Doe, Jo"], summaryMarkdown: summary, transcriptMarkdown: transcript)
        }
        do {
            let a = try run("s1")
            check(a.lastPathComponent == "\(d) Sync.md", "first name")
            var text = try String(contentsOf: a, encoding: .utf8)
            check(text.contains("attendees: [Ana, \"Doe, Jo\"]") && text.contains("duration: 25m")
                  && text.contains("aside-session: s1") && text.contains("## Action Items\n- "), "frontmatter/placeholders")
            check(!text.contains("# T\n") && text.contains("## Transcript\n\n[00:00:01] **You:** hi"), "h1 stripped")
            // pretend it was created earlier, then re-export
            try text.replacingOccurrences(of: "created: \(d)", with: "created: 2001-01-01").write(to: a, atomically: true, encoding: .utf8)
            let a2 = try run("s1", summary: "## Summary\nx\n\n## Decisions\n- y\n\n## Action Items\n- [ ] z")
            check(a2 == a, "same session overwrites")
            text = try String(contentsOf: a, encoding: .utf8)
            check(text.contains("created: 2001-01-01") && text.contains("## Summary") && !text.contains("- \n\n## Action"), "created kept")
            let b = try run("s2")
            check(b.lastPathComponent == "\(d) Sync 2.md", "second session gets 2")
            let own = tmp.appendingPathComponent("meetings/\(d) Sync 3.md")
            try "---\ntype: meeting\n---\nmine".write(to: own, atomically: true, encoding: .utf8)
            let c = try run("s3")
            check(c.lastPathComponent == "\(d) Sync 4.md", "skips user note")
            check(try String(contentsOf: own, encoding: .utf8).hasSuffix("mine"), "user note untouched")
            check(vault(containing: c) == nil, "no vault")
            try FileManager.default.createDirectory(at: tmp.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
            check(vault(containing: c)?.path == tmp.standardizedFileURL.path, "vault found")
            let note = URL(fileURLWithPath: "/v/Reunião a&b.md"), u = openURL(for: note)
            check(u.absoluteString.allSatisfy(\.isASCII)
                  && URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == note.path, "open url")
        } catch {
            fatalError("ObsidianExporter selfCheck threw: \(error)")
        }
        print("ObsidianExporter selfCheck OK")
    }
}
