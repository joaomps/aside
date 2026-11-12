import Foundation

/// One-time move of TraceClone-era data to Aside: the App Support folder (sessions,
/// dictations.json) and the `com.nox.traceclone` prefs (`tc.*` keys, hotkeys).
/// Must run before anything touches `SessionStore` (its init creates the new folder).
public enum LegacyMigration {
    static let oldDomain = "com.nox.traceclone"
    static let doneKey = "aside.migratedLegacy"

    public static func run() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let old = support.appendingPathComponent("TraceClone", isDirectory: true)
        if FileManager.default.fileExists(atPath: old.path) {
            let moved = merge(old, into: support.appendingPathComponent("Aside", isDirectory: true))
            DebugLog.log("migrate: moved \(moved) item(s) from App Support/TraceClone")
        }

        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        let legacy = defaults.persistentDomain(forName: oldDomain) ?? [:]
        var copied = 0
        for (key, value) in legacy {
            guard let new = newKey(for: key), defaults.object(forKey: new) == nil else { continue }
            defaults.set(value, forKey: new)
            copied += 1
        }
        defaults.set(true, forKey: doneKey)
        DebugLog.log("migrate: copied \(copied) pref(s) from \(oldDomain)")
    }

    /// `tc.x` → `aside.x`; KeyboardShortcuts entries keep their name; everything else is dropped.
    static func newKey(for old: String) -> String? {
        if old.hasPrefix("tc.") { return "aside." + old.dropFirst(3) }
        if old.hasPrefix("KeyboardShortcuts_") { return old }
        return nil
    }

    /// Move every child of `src` into `dst` without overwriting; directories present on
    /// both sides are merged recursively. Removes `src` once empty. Returns items moved.
    @discardableResult
    static func merge(_ src: URL, into dst: URL) -> Int {
        let fm = FileManager.default
        try? fm.createDirectory(at: dst, withIntermediateDirectories: true)
        var moved = 0
        for name in (try? fm.contentsOfDirectory(atPath: src.path)) ?? [] {
            let from = src.appendingPathComponent(name), to = dst.appendingPathComponent(name)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: to.path, isDirectory: &isDir) {
                if isDir.boolValue { moved += merge(from, into: to) } // file clash: keep both, skip
                continue
            }
            do { try fm.moveItem(at: from, to: to); moved += 1 }
            catch { DebugLog.log("migrate: FAILED \(name): \(error)") }
        }
        if ((try? fm.contentsOfDirectory(atPath: src.path)) ?? ["?"]).isEmpty { try? fm.removeItem(at: src) }
        return moved
    }

    public static func selfCheck() throws {
        precondition(newKey(for: "tc.fnDictation") == "aside.fnDictation", "migrate: tc. prefix")
        precondition(newKey(for: "KeyboardShortcuts_dictate") == "KeyboardShortcuts_dictate", "migrate: hotkeys")
        precondition(newKey(for: "NSWindow Frame x") == nil, "migrate: drops unknown keys")

        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("migrate-check-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        let src = tmp.appendingPathComponent("old"), dst = tmp.appendingPathComponent("new")
        try fm.createDirectory(at: src.appendingPathComponent("Sessions/a"), withIntermediateDirectories: true)
        try fm.createDirectory(at: src.appendingPathComponent("Sessions/b"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dst.appendingPathComponent("Sessions/b"), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: src.appendingPathComponent("dictations.json"))
        try Data("old".utf8).write(to: src.appendingPathComponent("Sessions/b/x.md"))
        try Data("new".utf8).write(to: dst.appendingPathComponent("Sessions/b/x.md"))
        merge(src, into: dst)
        precondition(fm.fileExists(atPath: dst.appendingPathComponent("Sessions/a").path), "migrate: session moved")
        precondition(fm.fileExists(atPath: dst.appendingPathComponent("dictations.json").path), "migrate: file moved")
        let kept = try String(contentsOf: dst.appendingPathComponent("Sessions/b/x.md"), encoding: .utf8)
        precondition(kept == "new", "migrate: no overwrite")
        precondition(fm.fileExists(atPath: src.appendingPathComponent("Sessions/b/x.md").path), "migrate: clash kept")
    }
}
