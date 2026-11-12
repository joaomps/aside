import AppKit
import AsideCore

/// Menu-bar item: record controls + a "Recent Sessions" list (Copy / Reveal / Open),
/// Preferences, Quit. Menu rebuilt on open so it reflects live state + new sessions.
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let store = SessionStore()

    weak var coordinator: RecordingCoordinator?
    weak var dictation: DictationController?
    var onPreferences: (() -> Void)?
    var onAddKeyMoment: (() -> Void)?

    func install() {
        item.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Aside")
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
    }

    /// Recording dot on the menu-bar icon for at-a-glance state.
    func refreshIcon() {
        let recording = coordinator?.isRecording == true
        let name = recording ? "waveform.circle.fill" : "waveform"
        item.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "Aside")
        item.button?.contentTintColor = recording ? .systemRed : nil
    }

    // MARK: menu (rebuilt each open)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let recording = coordinator?.isRecording == true

        let hint = NSMenuItem(title: "Dictate: hold 🌐 Fn in any app", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)
        menu.addItem(.separator())

        addItem(menu, recording ? "Stop Recording" : "Start Recording", #selector(toggleRec), key: "r")
        let km = addItem(menu, "Add Key Moment", #selector(addMoment), key: "k")
        km.isEnabled = recording
        menu.addItem(.separator())

        let recent = NSMenuItem(title: "Recent Sessions", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let sessions = store.recentSessions(limit: 12)
        if sessions.isEmpty {
            let empty = NSMenuItem(title: "No sessions yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            sub.addItem(empty)
        } else {
            for s in sessions { sub.addItem(sessionItem(s)) }
        }
        recent.submenu = sub
        menu.addItem(recent)

        let dict = NSMenuItem(title: "Recent Dictations", action: nil, keyEquivalent: "")
        let dsub = NSMenu()
        let entries = dictation?.history.entries ?? []
        if entries.isEmpty {
            let empty = NSMenuItem(title: "No dictations yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            dsub.addItem(empty)
        } else {
            for e in entries.prefix(8) {
                let title = e.text.count > 48 ? String(e.text.prefix(48)) + "…" : e.text
                let i = NSMenuItem(title: title, action: #selector(copyDictation(_:)), keyEquivalent: "")
                i.target = self
                i.representedObject = e.text
                i.toolTip = "\(Self.short.string(from: e.date))\(e.app.map { " · \($0)" } ?? "") — click to copy"
                dsub.addItem(i)
            }
        }
        dict.submenu = dsub
        menu.addItem(dict)
        menu.addItem(.separator())

        addItem(menu, "Preferences…", #selector(prefs), key: ",")
        addItem(menu, "Quit Aside", #selector(quit), key: "q")
    }

    private func sessionItem(_ s: Session) -> NSMenuItem {
        let dur = s.durationSeconds.map { " · \(TranscriptMerger.timecode($0))" } ?? ""
        let item = NSMenuItem(title: "\(s.title) · \(Self.short.string(from: s.startedAt))\(dur)",
                              action: nil, keyEquivalent: "")
        let folder = store.folder(for: s)
        let transcript = folder.appendingPathComponent(s.transcriptName)
        let sub = NSMenu()
        let open = NSMenuItem(title: "Open Transcript", action: #selector(openItem(_:)), keyEquivalent: "")
        open.target = self; open.representedObject = transcript; sub.addItem(open)
        let copy = NSMenuItem(title: "Copy Transcript", action: #selector(copyItem(_:)), keyEquivalent: "")
        copy.target = self; copy.representedObject = transcript; sub.addItem(copy)
        let summary = folder.appendingPathComponent(MeetingNotes.summaryFile)
        if FileManager.default.fileExists(atPath: summary.path) {
            let i = NSMenuItem(title: "Open Summary", action: #selector(openItem(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = summary; sub.addItem(i)
        } else {
            let i = NSMenuItem(title: MeetingNotes.useClaude ? "Summarize (Claude)" : "Summarize (local LLM)", action: #selector(summarize(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = s; sub.addItem(i)
        }
        let obs = NSMenuItem(title: "Export to Obsidian", action: #selector(exportObsidian(_:)), keyEquivalent: "")
        obs.target = self; obs.representedObject = s; sub.addItem(obs)
        let reveal = NSMenuItem(title: "Reveal in Finder", action: #selector(revealItem(_:)), keyEquivalent: "")
        reveal.target = self; reveal.representedObject = folder; sub.addItem(reveal)
        let others = s.speakers.filter { $0 != "You" }
        if !others.isEmpty {
            let name = NSMenuItem(title: "Name Speaker", action: nil, keyEquivalent: "")
            let people = NSMenu()
            for label in others {
                let i = NSMenuItem(title: label + "…", action: #selector(nameSpeaker(_:)), keyEquivalent: "")
                i.target = self; i.representedObject = (s, label); people.addItem(i)
            }
            name.submenu = people
            sub.addItem(name)
        }
        let tr = NSMenuItem(title: translating ? "Translating…" : "Translate", action: nil, keyEquivalent: "")
        if !translating {
            let langs = NSMenu()
            for (title, pair) in [("Portuguese → English", ("pt", "en")), ("English → Portuguese", ("en", "pt"))] {
                let i = NSMenuItem(title: title, action: #selector(translate(_:)), keyEquivalent: "")
                i.target = self; i.representedObject = (s, pair.0, pair.1); langs.addItem(i)
            }
            tr.submenu = langs
        }
        sub.addItem(tr)
        item.submenu = sub
        return item
    }

    @discardableResult
    private func addItem(_ menu: NSMenu, _ title: String, _ action: Selector, key: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = []  // menu shortcuts only fire when menu is open; the real
        i.target = self                    // global hotkeys live in KeyboardShortcuts.
        menu.addItem(i)
        return i
    }

    // MARK: actions

    @objc private func toggleRec() { coordinator?.toggle() }
    @objc private func addMoment() { onAddKeyMoment?() }
    @objc private func prefs() { onPreferences?() }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func openItem(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func copyItem(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func copyDictation(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func summarize(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? Session else { return }
        let folder = store.folder(for: s)
        Task {
            if await MeetingNotes.summarize(s, folder: folder) != nil {
                NSWorkspace.shared.open(folder.appendingPathComponent(MeetingNotes.summaryFile))
            }
        }
    }

    @objc private func exportObsidian(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? Session,
              MeetingNotes.exportFolder ?? MeetingNotes.chooseFolder() != nil else { return }
        do { MeetingNotes.open(try MeetingNotes.export(s, folder: store.folder(for: s))) }
        catch { DebugLog.log("obsidian: FAILED \(error)") }
    }

    private var translating = false

    /// Canary speech translation of a session → `transcript.<target>.md` next to the original,
    /// opened when done. Minutes per meeting; one at a time.
    @objc private func translate(_ sender: NSMenuItem) {
        guard !translating, let (s, src, dst) = sender.representedObject as? (Session, String, String) else { return }
        translating = true
        let folder = store.folder(for: s)
        Task {
            defer { translating = false }
            do {
                let md = try String(contentsOf: folder.appendingPathComponent(s.transcriptName), encoding: .utf8)
                let segs = try await SessionTranslator.translate(
                    transcript: md, micURL: folder.appendingPathComponent(s.micTrackName),
                    systemURL: folder.appendingPathComponent(s.systemTrackName), source: src, target: dst)
                let out = folder.appendingPathComponent("transcript.\(dst).md")
                try Data(TranscriptMerger.render(title: "\(s.title) (\(src) → \(dst))", startedAt: s.startedAt,
                                                 segments: segs, keyMoments: s.keyMoments).utf8).write(to: out)
                NSWorkspace.shared.open(out)
            } catch {
                DebugLog.log("translate: FAILED \(error)")
            }
        }
    }

    /// Rename one session speaker; the voice is remembered so future meetings use the name.
    @objc private func nameSpeaker(_ sender: NSMenuItem) {
        guard let (session, label) = sender.representedObject as? (Session, String) else { return }
        let alert = NSAlert()
        alert.messageText = "Who is \(label)?"
        alert.informativeText = "Renames them in this transcript. Aside will recognise this voice in future meetings."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = label.hasPrefix("Speaker ") ? "" : label
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let new = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !new.isEmpty, new != label, new != "You" else { return }
        do { _ = try store.renameSpeaker(label, to: new, in: session) }
        catch { DebugLog.log("speakers: rename FAILED \(error)") }
    }

    @objc private func revealItem(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private static let short: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "d MMM HH:mm"; return f
    }()
}
