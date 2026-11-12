import AppKit
import AsideCore

/// After a transcript: LM Studio summary + action items → `summary.md` (pref `aside.aiSummary`,
/// default on; silently skipped when LM Studio isn't running), then an Obsidian note
/// (pref `aside.obsidianExport`, default on). Never touches transcript.md.
enum MeetingNotes {
    static let summaryFile = "summary.md"

    private static var defaults: UserDefaults { .standard }
    static var summaryEnabled: Bool { defaults.object(forKey: "aside.aiSummary") as? Bool ?? true }
    static var exportEnabled: Bool { defaults.object(forKey: "aside.obsidianExport") as? Bool ?? true }

    static var summarizer: MeetingSummarizer {
        MeetingSummarizer(
            endpoint: URL(string: defaults.string(forKey: "aside.llmEndpoint") ?? "") ?? URL(string: "http://localhost:1234/v1")!,
            model: defaults.string(forKey: "aside.llmModel").flatMap { $0.isEmpty ? nil : $0 } ?? "qwen/qwen3.5-9b")
    }

    /// Where notes go (pref `aside.obsidianFolder`); nil until the user picks one.
    static var exportFolder: URL? {
        defaults.string(forKey: "aside.obsidianFolder").flatMap {
            $0.isEmpty ? nil : URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true)
        }
    }

    /// Folder picker; saves the choice.
    @MainActor static func chooseFolder() -> URL? {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Use Folder"
        p.message = "Where should meeting notes go? Any folder in any Obsidian vault."
        p.directoryURL = exportFolder
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK, let url = p.url else { return nil }
        defaults.set(url.path, forKey: "aside.obsidianFolder")
        return url
    }

    /// In Obsidian when the note sits in a vault, else the default markdown app.
    static func open(_ note: URL) {
        NSWorkspace.shared.open(ObsidianExporter.vault(containing: note) != nil ? ObsidianExporter.openURL(for: note) : note)
    }

    /// Calendar attendees plus named speakers ("Speaker N" / "Them" / "You" aren't people).
    static func attendees(_ s: Session) -> [String] {
        let named = s.speakers.filter { $0 != "You" && $0 != "Them" && !$0.hasPrefix("Speaker ") }
        var seen = Set<String>()
        return ((s.attendees ?? []) + named).filter { seen.insert($0.lowercased()).inserted }
    }

    /// Pref `aside.llmProvider`: "local" (LM Studio, default) or "claude" (Claude Code CLI, cloud).
    static var useClaude: Bool { defaults.string(forKey: "aside.llmProvider") == "claude" }
    static var claudeModel: String { defaults.string(forKey: "aside.claudeModel") ?? "opus" }

    /// Writes summary.md; nil when LM Studio is down or the call fails.
    @discardableResult
    static func summarize(_ s: Session, folder: URL) async -> String? {
        let llm = summarizer
        if !useClaude, await !llm.isAvailable() {
            DebugLog.log("summary: LM Studio not reachable at \(llm.endpoint) — skipped")
            return nil
        }
        do {
            let md = try String(contentsOf: folder.appendingPathComponent(s.transcriptName), encoding: .utf8)
            let out = try await (useClaude ? MeetingSummarizer.claude(transcript: md, title: s.title, model: claudeModel)
                                           : llm.summarize(transcript: md, title: s.title)).markdown
            try Data(out.utf8).write(to: folder.appendingPathComponent(summaryFile))
            DebugLog.log("summary: wrote \(summaryFile) for \(s.title)")
            return out
        } catch {
            DebugLog.log("summary: FAILED \(error)")
            return nil
        }
    }

    @discardableResult
    static func export(_ s: Session, folder: URL) throws -> URL {
        guard let dir = exportFolder else { throw AsideError("no Obsidian folder chosen (Preferences ▸ Meeting notes)") }
        let transcript = try String(contentsOf: folder.appendingPathComponent(s.transcriptName), encoding: .utf8)
        let summary = try? String(contentsOf: folder.appendingPathComponent(summaryFile), encoding: .utf8)
        return try ObsidianExporter(directory: dir).export(sessionID: s.id.uuidString, title: s.title, startedAt: s.startedAt,
                                   durationSeconds: s.durationSeconds, attendees: attendees(s),
                                   summaryMarkdown: summary, transcriptMarkdown: transcript)
    }

    /// Post-transcript chain run by the coordinator.
    static func run(_ s: Session, folder: URL) async {
        if summaryEnabled { await summarize(s, folder: folder) }
        guard exportEnabled else { return }
        guard exportFolder != nil else { DebugLog.log("obsidian: no folder chosen — skipped"); return }
        do { try export(s, folder: folder) } catch { DebugLog.log("obsidian: FAILED \(error)") }
    }
}
