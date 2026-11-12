import AppKit
import AsideCore

// Menu-bar agent entry point. Top-level code runs on the main thread; assert MainActor
// so we can touch the @MainActor AppDelegate. NSApplication.run() blocks until quit, so
// the local delegate stays retained (NSApplication.delegate is weak).
LegacyMigration.run() // before AppDelegate: SessionStore.init creates the new folder

MainActor.assumeIsolated {
    let delegate = AppDelegate()
    NSApplication.shared.delegate = delegate
    NSApplication.shared.run()
}
