import AppKit
import ApplicationServices

/// Puts dictated text into the frontmost app: pasteboard + synthetic ⌘V (needs the
/// Accessibility grant), then restores the previous pasteboard so the user's clipboard
/// survives. Untrusted fallback: leave the text on the clipboard and prompt.
@MainActor
enum TextInserter {
    static var trusted: Bool { AXIsProcessTrusted() }

    static func promptForAccess() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(opts)
    }

    /// Returns true if pasted; false = copy-only (no Accessibility yet).
    @discardableResult
    static func insert(_ text: String) -> Bool {
        let pb = NSPasteboard.general
        guard trusted else {
            pb.clearContents()
            pb.setString(text, forType: .string)
            promptForAccess()
            return false
        }
        let saved: [NSPasteboardItem] = (pb.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
        pb.clearContents()
        pb.setString(text, forType: .string)

        // Small beat so the target app sees the new pasteboard before ⌘V lands.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            postCmdV()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                pb.clearContents()
                if !saved.isEmpty { pb.writeObjects(saved) }
            }
        }
        return true
    }

    private static func postCmdV() {
        let src = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: down) // kVK_ANSI_V
            e?.flags = .maskCommand
            e?.post(tap: .cghidEventTap)
        }
    }
}
