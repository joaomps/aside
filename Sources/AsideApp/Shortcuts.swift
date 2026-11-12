import KeyboardShortcuts

// Global hotkeys (no Accessibility permission). v3 API uses `initial:`.
// Modifier-heavy defaults so they don't hijack common ⌘R/⌘K inside other apps.
extension KeyboardShortcuts.Name {
    static let toggleRecording = Self("toggleRecording", initial: .init(.r, modifiers: [.command, .option])) // ⌥⌘R
    static let addKeyMoment    = Self("addKeyMoment",    initial: .init(.k, modifiers: [.command, .option])) // ⌥⌘K
    static let summonOverlay   = Self("summonOverlay",   initial: .init(.t, modifiers: [.command, .option])) // ⌥⌘T
    static let dictate         = Self("dictate") // hold-to-dictate alternative; Fn (🌐) is the primary
}
