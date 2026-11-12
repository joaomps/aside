import AppKit
import KeyboardShortcuts
import ServiceManagement
import AsideCore
import SwiftUI

/// Preferences live in a normal key window, so SwiftUI + the KeyboardShortcuts.Recorder
/// rebind UI work without the non-key-panel caveats.
struct PreferencesView: View {
    @AppStorage("aside.transcriptEngine") private var engine = "fast"
    @AppStorage("aside.modelVersion") private var model = "v3"
    @AppStorage("aside.language") private var language = "auto"
    @AppStorage("aside.showBarWhileRecording") private var showBar = true
    @AppStorage("aside.fnDictation") private var fnDictation = true
    @AppStorage("aside.dictationSounds") private var dictationSounds = true
    @AppStorage("aside.aiPolish") private var aiPolish = false
    @AppStorage("aside.dictionary") private var dictionary = ""
    @AppStorage("aside.aiSummary") private var aiSummary = true
    @AppStorage("aside.autoDetect") private var autoDetect = true
    @State private var launchAtLogin = Self.loginItemOn
    // .requiresApproval counts as on: reporting it off would re-fire onChange and unregister.
    private static var loginItemOn: Bool { [.enabled, .requiresApproval].contains(SMAppService.mainApp.status) }
    @AppStorage("aside.llmModel") private var llmModel = "qwen/qwen3.5-9b"
    @AppStorage("aside.obsidianExport") private var obsidianExport = true
    @AppStorage("aside.obsidianFolder") private var obsidianFolder = ""
    @AppStorage("aside.llmEndpoint") private var llmEndpoint = "http://localhost:1234/v1"
    @AppStorage("aside.llmProvider") private var llmProvider = "local"
    @AppStorage("aside.claudeModel") private var claudeModel = "opus"
    @State private var llmModels: [String] = []

    var body: some View {
        Form {
            Section("Dictation") {
                Toggle("Hold 🌐 Fn to dictate anywhere", isOn: $fnDictation)
                KeyboardShortcuts.Recorder("Alternate hold-to-dictate key:", name: .dictate)
                Toggle("Play start / stop sounds", isOn: $dictationSounds)
                Toggle("AI polish (rewrite into clean prose)", isOn: $aiPolish)
                if #available(macOS 26.0, *), aiPolish, !TextPolisher.available {
                    Text("⚠️ Apple Intelligence is off — enable it in System Settings ▸ Apple Intelligence & Siri, or polish is skipped.")
                        .font(.caption).foregroundStyle(.orange)
                }
                Text("Hold to talk, release to insert at the cursor. Quick-tap 🌐 for hands-free — tap again to finish. Set System Settings ▸ Keyboard ▸ “Press 🌐 key” to “Do Nothing”, and grant Accessibility so text can be inserted. AI polish uses Apple's on-device model (needs Apple Intelligence; adds ~a second).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Dictionary") {
                TextEditor(text: $dictionary)
                    .font(.system(.caption, design: .monospaced))
                    .frame(height: 64)
                Text("One rule per line: “misheard -> Replacement”, or a single word to force its casing (e.g. “SaaS”).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Shortcuts") {
                KeyboardShortcuts.Recorder("Start / stop recording:", name: .toggleRecording)
                KeyboardShortcuts.Recorder("Add key moment:", name: .addKeyMoment)
                KeyboardShortcuts.Recorder("Show / hide bar:", name: .summonOverlay)
            }
            Section("Transcription") {
                Picker("Transcript engine:", selection: $engine) {
                    Text("Fast (Parakeet)").tag("fast")
                    Text("Multilingual (Nemotron 0.6B)").tag("nemotron")
                    Text("Best (Whisper large-v3-turbo)").tag("best")
                }
                if engine == "nemotron" {
                    Picker("Language:", selection: $language) {
                        Text("Auto-detect").tag("auto")
                        Text("Português").tag("pt")
                        Text("English").tag("en")
                        Text("Español").tag("es")
                        Text("Français").tag("fr")
                        Text("Deutsch").tag("de")
                        Text("Italiano").tag("it")
                    }
                }
                if engine == "fast" {
                    Picker("Parakeet model:", selection: $model) {
                        Text("Multilingual (v3)").tag("v3")
                        Text("English-only (v2)").tag("v2")
                    }
                }
                Text(engine == "best"
                     ? "Best: highest accuracy on messy meeting audio. First use downloads ~1 GB; slower per meeting (seconds on Apple silicon). Live recap uses Parakeet (English)."
                     : engine == "nemotron"
                     ? "Multilingual: NVIDIA Nemotron Unified, 25 European languages incl. Portuguese, with numbers/punctuation. First use downloads ~1.2 GB. Live recap also uses Nemotron (~2 s behind)."
                     : "Fast: Parakeet runs in seconds and is great for clean audio. First use downloads ~500 MB. Fully offline after. Live recap uses Parakeet (English).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Meeting notes") {
                Toggle("Summary + action items", isOn: $aiSummary)
                if aiSummary {
                    Picker("With:", selection: $llmProvider) {
                        Text("Local LLM (LM Studio)").tag("local")
                        Text("Claude (Claude Code CLI)").tag("claude")
                    }
                }
                if aiSummary && llmProvider == "claude" {
                    Picker("Model:", selection: $claudeModel) {
                        ForEach(["opus", "sonnet", "haiku"], id: \.self) { Text($0.capitalized).tag($0) }
                    }
                    Text("Sends the transcript to Anthropic through your Claude Code login (`claude` must be installed and signed in).")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if aiSummary && llmProvider == "local" {
                    TextField("Server:", text: $llmEndpoint)
                    HStack {
                        if llmModels.isEmpty {
                            TextField("Model:", text: $llmModel)
                        } else {
                            Picker("Model:", selection: $llmModel) {
                                ForEach(llmModels.contains(llmModel) ? llmModels : [llmModel] + llmModels, id: \.self) { Text($0).tag($0) }
                            }
                        }
                        Button("Refresh") { Task { await loadModels() } }
                    }
                    if llmModels.isEmpty {
                        Text("⚠️ No models found — start LM Studio's local server, then Refresh.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                Toggle("Export each meeting to Obsidian", isOn: $obsidianExport)
                if obsidianExport {
                    HStack {
                        Text(obsidianFolder.isEmpty ? "No folder chosen" : (obsidianFolder as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(obsidianFolder.isEmpty ? .orange : .primary)
                        Spacer()
                        Button("Choose…") { if let u = MeetingNotes.chooseFolder() { obsidianFolder = u.path } }
                    }
                    if !obsidianFolder.isEmpty {
                        Text(ObsidianExporter.vault(containing: URL(fileURLWithPath: obsidianFolder)).map { "Vault: \($0.lastPathComponent)" }
                             ?? "⚠️ Not inside an Obsidian vault — notes are saved but open in your default app.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text("Summary runs after the transcript. Local: LM Studio's server (other OpenAI-compatible servers may work), skipped when it isn't running.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("General") {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        do { try on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }
                        catch { DebugLog.log("launch: login item \(on ? "register" : "unregister") FAILED \(error)") }
                        launchAtLogin = Self.loginItemOn
                    }
                if launchAtLogin, SMAppService.mainApp.status == .requiresApproval {
                    Text("Approve Aside in System Settings ▸ General ▸ Login Items.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Section("Overlay") {
                Toggle("Show the bar while recording", isOn: $showBar)
                Toggle("Offer to record Teams / Google Meet calls", isOn: $autoDetect)
                Text("Detects a Teams call or a Meet tab (Chrome, Arc, Safari) using the mic; click the bar to record only that app's audio. Meet needs Accessibility to read tab titles.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task(id: llmEndpoint) { await loadModels() }
        .frame(width: 460, height: 720)
    }
}

extension PreferencesView {
    private func loadModels() async {
        let url = URL(string: llmEndpoint) ?? URL(string: "http://localhost:1234/v1")!
        llmModels = await MeetingSummarizer(endpoint: url).models()
    }
}

@MainActor
final class PreferencesWindowController {
    private var window: NSWindow?

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 720),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = "Aside Preferences"
            // The grouped Form is List-backed and reports ideal size 0 pre-layout; with the
            // default sizingOptions the hosting view collapses the window to 0×0 (invisible
            // here, crashes elsewhere). Never let SwiftUI drive the window frame.
            let host = NSHostingView(rootView: PreferencesView())
            host.sizingOptions = []
            w.contentView = host
            w.setContentSize(NSSize(width: 460, height: 720))
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
