import AppKit
import KeyboardShortcuts
import AsideCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let coordinator = RecordingCoordinator()
    private let overlay = OverlayController()
    private let statusItem = StatusItemController()
    private let prefs = PreferencesWindowController()
    private let dictation = DictationController()
    private let dictationHUD = DictationHUD()
    private let fnMonitor = FnKeyMonitor()
    private var defaultsObserver: NSObjectProtocol?
    private let detector = MeetingDetector()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory) // menu-bar agent, no Dock icon

        overlay.coordinator = coordinator
        overlay.onNoteCommit = { [weak self] text in self?.coordinator.addKeyMoment(text) }

        statusItem.coordinator = coordinator
        statusItem.dictation = dictation
        statusItem.onPreferences = { [weak self] in self?.prefs.show() }
        statusItem.onAddKeyMoment = { [weak self] in self?.triggerKeyMoment() }
        statusItem.install()

        coordinator.onStateChange = { [weak self] in self?.handleStateChange() }

        KeyboardShortcuts.onKeyDown(for: .toggleRecording) { [weak self] in self?.coordinator.toggle() }
        KeyboardShortcuts.onKeyDown(for: .addKeyMoment) { [weak self] in self?.triggerKeyMoment() }
        KeyboardShortcuts.onKeyDown(for: .summonOverlay) { [weak self] in self?.overlay.toggleVisibility() }

        installDictation()
        installMeetingDetection()
        coordinator.requestCalendarAccess()
        DebugLog.log("launch: Aside ready")
    }

    // MARK: dictation (Wispr Flow mode)

    private func installDictation() {
        dictationHUD.liftAboveBar = { [weak self] in self?.coordinator.state != .idle }
        dictation.onStateChange = { [weak self] state in
            guard let self else { return }
            switch state {
            case .idle: dictationHUD.hideUnlessFlashing()
            case .listening(let handsFree): dictationHUD.showListening(handsFree: handsFree)
            case .transcribing: break // onStatus paints the pill
            }
        }
        dictation.onLevel = { [weak self] level in self?.dictationHUD.setLevel(level) }
        dictation.onStatus = { [weak self] text in self?.dictationHUD.showStatus(text) }
        dictation.onFlash = { [weak self] text in self?.dictationHUD.flash(text) }

        fnMonitor.onDown = { [weak self] in self?.dictation.fnDown() }
        fnMonitor.onUp = { [weak self] in self?.dictation.fnUp() }
        KeyboardShortcuts.onKeyDown(for: .dictate) { [weak self] in self?.dictation.holdDown() }
        KeyboardShortcuts.onKeyUp(for: .dictate) { [weak self] in self?.dictation.holdUp() }

        updateFnMonitor()
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.updateFnMonitor(); self?.updateDetector() } }

        if Self.fnDictationEnabled, !TextInserter.trusted { TextInserter.promptForAccess() }
        dictation.preload()
    }

    private static var fnDictationEnabled: Bool {
        UserDefaults.standard.object(forKey: "aside.fnDictation") as? Bool ?? true
    }

    private func updateFnMonitor() {
        let enabled = Self.fnDictationEnabled
        if enabled, !fnMonitor.isRunning { fnMonitor.start() }
        else if !enabled, fnMonitor.isRunning { fnMonitor.stop() }
    }

    // MARK: meeting auto-detect (Teams app, Google Meet in Chrome/Arc/Safari)

    private func installMeetingDetection() {
        detector.onChange = { [weak self] meeting in
            guard let self, self.coordinator.state == .idle else { return }
            guard let meeting else { self.overlay.hide(); return }
            self.overlay.showPrompt("📞 \(meeting.app) call detected — click to record") { [weak self] in
                self?.coordinator.start(meeting: meeting)
            }
        }
        updateDetector()
    }

    private func updateDetector() {
        let on = UserDefaults.standard.object(forKey: "aside.autoDetect") as? Bool ?? true
        if on { detector.start() } else { detector.stop() }
    }

    private func triggerKeyMoment() {
        guard coordinator.isRecording else { return }
        overlay.beginNote()
    }

    private func handleStateChange() {
        statusItem.refreshIcon()
        let showBar = UserDefaults.standard.object(forKey: "aside.showBarWhileRecording") as? Bool ?? true
        switch coordinator.state {
        case .recording, .processing: if showBar { overlay.showRecording() }
        case .idle: overlay.hide()
        }
    }
}
