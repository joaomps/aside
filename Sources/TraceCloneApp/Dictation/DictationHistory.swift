import Foundation

struct DictationEntry: Codable {
    let date: Date
    let text: String
    let app: String? // frontmost app the text was inserted into
}

/// Last 50 dictations, persisted next to the session store.
@MainActor
final class DictationHistory {
    private let url: URL
    private(set) var entries: [DictationEntry] = []

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TraceClone")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("dictations.json")
        if let data = try? Data(contentsOf: url),
           let list = try? JSONDecoder().decode([DictationEntry].self, from: data) {
            entries = list
        }
    }

    func add(text: String, app: String?) {
        entries.insert(DictationEntry(date: Date(), text: text, app: app), at: 0)
        if entries.count > 50 { entries.removeLast(entries.count - 50) }
        if let data = try? JSONEncoder().encode(entries) { try? data.write(to: url) }
    }
}
