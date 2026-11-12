import AppKit
import AsideCore

/// Bottom-center floating bar that shows over any app (incl. fullscreen Zoom), never steals
/// focus — except while the ⌘K note field is active. Pure AppKit to avoid the
/// SwiftUI-in-non-key-panel observation pitfall and to keep first-responder control.

/// Becomes key ONLY while `allowKey` is set (note mode). Default false = never key.
final class NoteBarPanel: NSPanel {
    var allowKey = false
    override var canBecomeKey: Bool { allowKey }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class OverlayController: NSObject, NSTextFieldDelegate {
    private let barWidth: CGFloat = 460
    private let barHeight: CGFloat = 40
    private let bottomMargin: CGFloat = 16

    private var panel: NoteBarPanel?
    private let bar = OverlayBarView()
    private var elapsedTimer: Timer?
    private var screenObserver: NSObjectProtocol?

    weak var coordinator: RecordingCoordinator?
    var onNoteCommit: ((String) -> Void)?

    // MARK: visibility

    func showRecording() {
        ensurePanel()
        bar.onClick = nil
        promptTimeout?.invalidate()
        bar.setMode(.recording)
        positionAndOrderFront()
        startTimer()
    }

    func toggleVisibility() {
        if panel?.isVisible == true { hide() } else { showRecording() }
    }

    func hide() {
        stopTimer()
        bar.onClick = nil
        promptTimeout?.invalidate()
        panel?.orderOut(nil)
    }

    private var promptTimeout: Timer?

    /// Idle-bar prompt ("Teams call detected — click to record"); a click runs `action`.
    /// Gone after 30 s or on `hide()`.
    func showPrompt(_ text: String, action: @escaping () -> Void) {
        ensurePanel()
        stopTimer()
        bar.setMode(.idle)
        bar.setPrompt(text)
        bar.onClick = { [weak self] in self?.hide(); action() }
        positionAndOrderFront()
        promptTimeout?.invalidate()
        promptTimeout = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { if self?.coordinator?.state == .idle { self?.hide() } }
        }
    }

    // MARK: ⌘K note mode

    func beginNote() {
        ensurePanel()
        positionAndOrderFront()
        bar.setMode(.note)
        panel?.allowKey = true
        panel?.makeKeyAndOrderFront(nil)          // safe: .nonactivatingPanel ⇒ app stays inactive
        panel?.makeFirstResponder(bar.noteField)
    }

    private func endNote(commit: Bool) {
        let text = bar.noteField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        bar.noteField.stringValue = ""
        if let panel {
            panel.makeFirstResponder(nil)
            panel.allowKey = false
            panel.resignKey()                      // hand key back to the frontmost app
        }
        bar.setMode(coordinator?.isRecording == true ? .recording : .idle)
        if commit, !text.isEmpty { onNoteCommit?(text) }
    }

    // Enter commits, Esc cancels.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)): endNote(commit: true); return true
        case #selector(NSResponder.cancelOperation(_:)): endNote(commit: false); return true
        default: return false
        }
    }

    // MARK: panel plumbing

    private func ensurePanel() {
        guard panel == nil else { return }
        let p = NoteBarPanel(
            contentRect: NSRect(x: 0, y: 0, width: barWidth, height: barHeight),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false               // LOAD-BEARING: app is never active
        p.becomesKeyOnlyIfNeeded = true
        p.worksWhenModal = true
        p.isMovableByWindowBackground = false
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow))) // == .statusBar (25)
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.animationBehavior = .none
        bar.noteField.delegate = self
        p.contentView = bar
        panel = p

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.position() } }
    }

    private func positionAndOrderFront() {
        position()
        // orderOut→orderFrontRegardless re-registers the all-Spaces panel on the active Space.
        panel?.orderOut(nil)
        panel?.orderFrontRegardless()
    }

    private func position() {
        guard let panel else { return }
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let v = screen?.visibleFrame else { return }
        let origin = NSPoint(x: v.midX - barWidth / 2, y: v.minY + bottomMargin)
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: barWidth, height: barHeight)), display: true)
    }

    private func startTimer() {
        stopTimer()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let c = self.coordinator else { return }
                self.bar.setStatus(elapsed: c.elapsed, processing: c.state == .processing,
                                   statusText: c.processingStatus, recap: c.recapText)
            }
        }
        bar.setStatus(elapsed: coordinator?.elapsed ?? 0, processing: false,
                      statusText: "", recap: "")
    }

    private func stopTimer() { elapsedTimer?.invalidate(); elapsedTimer = nil }
}

/// The bar's content view: red dot + status label, or the note field in note mode.
final class OverlayBarView: NSView {
    enum Mode { case idle, recording, note }

    private let dot = NSView()
    private let statusLabel = NSTextField(labelWithString: "")
    let noteField = NSTextField()
    private let stack = NSStackView()
    var onClick: (() -> Void)?

    // Never-key panel: take the first click so the prompt works without activating Aside.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick?() ?? super.mouseDown(with: event) }
    // Prompt mode: the whole bar is the button, whatever the label does with clicks.
    override func hitTest(_ point: NSPoint) -> NSView? {
        onClick != nil && frame.contains(point) ? self : super.hitTest(point)
    }

    func setPrompt(_ text: String) { statusLabel.stringValue = text }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 0.92).cgColor

        dot.wantsLayer = true
        dot.layer?.backgroundColor = NSColor.systemRed.cgColor
        dot.layer?.cornerRadius = 5
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 10).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 10).isActive = true

        statusLabel.textColor = .white
        statusLabel.font = .systemFont(ofSize: 13, weight: .medium)
        statusLabel.backgroundColor = .clear
        statusLabel.isBordered = false
        statusLabel.isEditable = false

        noteField.placeholderString = "Key moment — type a note, ⏎ to flag"
        noteField.font = .systemFont(ofSize: 13)
        noteField.bezelStyle = .roundedBezel
        noteField.focusRingType = .none
        noteField.translatesAutoresizingMaskIntoConstraints = false
        noteField.widthAnchor.constraint(equalToConstant: 360).isActive = true
        noteField.isHidden = true

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(dot)
        stack.addArrangedSubview(statusLabel)
        stack.addArrangedSubview(noteField)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setMode(.idle)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func setMode(_ mode: Mode) {
        switch mode {
        case .idle:
            dot.isHidden = true
            statusLabel.isHidden = false
            noteField.isHidden = true
            statusLabel.stringValue = "Aside — ⌥⌘R to record"
        case .recording:
            dot.isHidden = false
            statusLabel.isHidden = false
            noteField.isHidden = true
        case .note:
            dot.isHidden = false
            statusLabel.isHidden = true
            noteField.isHidden = false
        }
    }

    func setStatus(elapsed: TimeInterval, processing: Bool, statusText: String, recap: String) {
        if processing {
            dot.isHidden = true
            statusLabel.stringValue = statusText.isEmpty ? "Transcribing…" : statusText
            return
        }
        dot.isHidden = false
        if !recap.isEmpty {
            statusLabel.stringValue = String(recap.suffix(72)) // rolling live recap tail
        } else {
            statusLabel.stringValue = "\(TranscriptMerger.timecode(elapsed))  ·  ⌥⌘K flag  ·  ⌥⌘R stop"
        }
    }
}
