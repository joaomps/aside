import AppKit

/// Wispr-style bottom-center pill: live waveform while listening, status text while
/// transcribing, brief result flash. Never takes focus (same nonactivating panel recipe
/// as the note bar; see NOTES-api.md).
final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class DictationHUD {
    private let width: CGFloat = 280
    private let height: CGFloat = 38

    private var panel: HUDPanel?
    private let view = HUDView()
    private var flashTimer: Timer?

    /// Meeting bar occupies the bottom slot — lift the pill above it when visible.
    var liftAboveBar: (() -> Bool)?

    func showListening(handsFree: Bool) {
        flashTimer?.invalidate(); flashTimer = nil
        ensurePanel()
        view.mode = handsFree ? .listeningHandsFree : .listening
        orderFront()
    }

    func showStatus(_ text: String) {
        ensurePanel()
        view.statusText = text
        view.mode = .status
        orderFront()
    }

    func setLevel(_ level: Float) { view.pushLevel(level) }

    func flash(_ text: String) {
        showStatus(text)
        flashTimer?.invalidate()
        flashTimer = Timer.scheduledTimer(withTimeInterval: 1.1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
    }

    func hide() {
        flashTimer?.invalidate(); flashTimer = nil
        panel?.orderOut(nil)
    }

    /// Idle transition: flashes outlive it, silent cancels hide immediately.
    func hideUnlessFlashing() {
        guard flashTimer == nil else { return }
        hide()
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        let p = HUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.isMovableByWindowBackground = false
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)))
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.animationBehavior = .none
        p.contentView = view
        panel = p
    }

    private func orderFront() {
        position()
        panel?.orderOut(nil) // re-register the all-Spaces panel on the active Space
        panel?.orderFrontRegardless()
    }

    private func position() {
        guard let panel else { return }
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let v = screen?.visibleFrame else { return }
        let bottom: CGFloat = (liftAboveBar?() == true) ? 64 : 16
        panel.setFrame(NSRect(x: v.midX - width / 2, y: v.minY + bottom,
                              width: width, height: height), display: true)
    }
}

// MARK: - content view

final class HUDView: NSView {
    enum Mode { case listening, listeningHandsFree, status }

    var mode: Mode = .listening { didSet { apply() } }
    var statusText: String = "" { didSet { label.stringValue = statusText } }

    private let dot = NSView()
    private let bars = LevelBarsView()
    private let label = NSTextField(labelWithString: "")
    private let stack = NSStackView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 19
        layer?.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 0.92).cgColor

        dot.wantsLayer = true
        dot.layer?.backgroundColor = NSColor.systemRed.cgColor
        dot.layer?.cornerRadius = 4
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 8).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 8).isActive = true

        bars.translatesAutoresizingMaskIntoConstraints = false
        bars.widthAnchor.constraint(equalToConstant: 110).isActive = true
        bars.heightAnchor.constraint(equalToConstant: 26).isActive = true

        label.textColor = .white
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.lineBreakMode = .byTruncatingTail

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(dot)
        stack.addArrangedSubview(bars)
        stack.addArrangedSubview(label)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
        ])
        apply()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func pushLevel(_ l: Float) { bars.push(l) }

    private func apply() {
        switch mode {
        case .listening:
            dot.isHidden = false; bars.isHidden = false; label.isHidden = true
        case .listeningHandsFree:
            dot.isHidden = false; bars.isHidden = false; label.isHidden = false
            label.stringValue = "tap 🌐 to finish"
        case .status:
            dot.isHidden = true; bars.isHidden = true; label.isHidden = false
        }
    }
}

/// Scrolling waveform: newest mic RMS pushes in from the right.
final class LevelBarsView: NSView {
    private var levels = [Float](repeating: 0, count: 16)

    func push(_ raw: Float) {
        levels.removeFirst()
        levels.append(min(1, raw * 8)) // typical speech RMS ~0.02–0.12 → visible motion
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.withAlphaComponent(0.9).setFill()
        let barWidth: CGFloat = 3, gap: CGFloat = 4
        let total = CGFloat(levels.count) * barWidth + CGFloat(levels.count - 1) * gap
        var x = (bounds.width - total) / 2
        for l in levels {
            let h = max(3, CGFloat(l) * (bounds.height - 4))
            let r = NSRect(x: x, y: (bounds.height - h) / 2, width: barWidth, height: h)
            NSBezierPath(roundedRect: r, xRadius: 1.5, yRadius: 1.5).fill()
            x += barWidth + gap
        }
    }
}
