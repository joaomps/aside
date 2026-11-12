import AppKit
import AsideCore

/// Watches the physical Fn/🌐 key (keyCode 63) via NSEvent flagsChanged monitors.
/// The global monitor needs the same Accessibility grant the paste path already
/// requires. Hold-vs-tap semantics live in DictationController.
@MainActor
final class FnKeyMonitor {
    var onDown: (() -> Void)?
    var onUp: (() -> Void)?

    private var monitors: [Any] = []
    private var isDown = false

    var isRunning: Bool { !monitors.isEmpty }

    func start() {
        guard monitors.isEmpty else { return }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e) }
        }) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e) }
            return e
        }) { monitors.append(l) }
        DebugLog.log("dictation: Fn monitor started")
    }

    func stop() {
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors = []
        isDown = false
        DebugLog.log("dictation: Fn monitor stopped")
    }

    private func handle(_ e: NSEvent) {
        guard e.keyCode == 63 else { return } // kVK_Function — not other modifiers
        let down = e.modifierFlags.contains(.function)
        guard down != isDown else { return }
        isDown = down
        down ? onDown?() : onUp?()
    }
}
