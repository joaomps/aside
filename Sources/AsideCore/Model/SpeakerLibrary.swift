import FluidAudio
import Foundation

/// People you've named, as diarizer voice embeddings (256-d WeSpeaker), in
/// `App Support/Aside/speakers.json`. A new meeting's speakers are matched by cosine distance
/// so a known voice is labelled "Ana" instead of "Speaker 2". Naming happens per session from
/// the menu bar ("Name Speaker"), which also feeds that voice back in here.
public struct SpeakerLibrary {
    struct Person: Codable {
        var name: String
        var embeddings: [[Float]]   // newest last; several samples cope with mic/room changes
    }

    /// Cosine distance (0 = identical). Measured on 3 real meetings (`SmokeTest voices`): the same
    /// voice across meetings 0.18–0.22; different people in one meeting as close as 0.38, so
    /// FluidAudio's in-meeting 0.65 would mislabel people.
    static let maxDistance: Float = 0.3
    static let samplesPerPerson = 10

    public let url: URL

    public init(url: URL? = nil) {
        self.url = url ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Aside/speakers.json")
    }

    func load() -> [Person] {
        (try? JSONDecoder().decode([Person].self, from: Data(contentsOf: url))) ?? []
    }

    /// raw diarizer id → nearest known name within `maxDistance`. A name may cover several raw
    /// ids: the diarizer often splits one person into clusters, and they should merge.
    public func names(for embeddings: [String: [Float]]) -> [String: String] {
        let people = load()
        var out: [String: String] = [:]
        for (raw, e) in embeddings {
            let best = people.map { p in
                (p.name, p.embeddings.map { SpeakerUtilities.cosineDistance(e, $0) }.min() ?? .infinity)
            }.min { $0.1 < $1.1 }
            if let best, best.1 < Self.maxDistance { out[raw] = best.0 }
        }
        if !out.isEmpty { DebugLog.log("speakers: recognised \(out.values.sorted())") }
        return out
    }

    public func remember(name: String, embedding: [Float]) throws {
        var people = load()
        if let i = people.firstIndex(where: { $0.name == name }) {
            people[i].embeddings = Array((people[i].embeddings + [embedding]).suffix(Self.samplesPerPerson))
        } else {
            people.append(Person(name: name, embeddings: [embedding]))
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(people).write(to: url, options: .atomic)
    }

    public static func selfCheck() throws {
        let lib = SpeakerLibrary(url: FileManager.default.temporaryDirectory
            .appendingPathComponent("speakers-check-\(UUID().uuidString).json"))
        defer { try? FileManager.default.removeItem(at: lib.url) }
        let a: [Float] = [1, 0, 0], b: [Float] = [0, 1, 0]
        try lib.remember(name: "Ana", embedding: a)
        try lib.remember(name: "Rui", embedding: b)
        let got = lib.names(for: ["S1": [0.9, 0.1, 0], "S2": [0.95, 0.05, 0], "S3": [0, 0, 1], "S4": [0.1, 0.9, 0]])
        precondition(got == ["S1": "Ana", "S2": "Ana", "S4": "Rui"], "speakers: nearest name, split clusters merge, far voice unnamed")
    }
}
