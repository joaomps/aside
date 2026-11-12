import EventKit
import Foundation

public struct MeetingEvent: Sendable, Equatable {
    public let title: String
    public let start: Date
    public let end: Date
    public let attendees: [String]
    public let url: URL?
}

/// Names a recording after the Apple Calendar event happening now (needs Calendar full access).
public final class CalendarContext {
    private let store = EKEventStore()

    public init() {}

    public var hasAccess: Bool {
        let status = EKEventStore.authorizationStatus(for: .event)
        return status == .fullAccess  // .authorized shares rawValue 3 (deprecated alias)
    }

    public func requestAccess() async -> Bool {
        do {
            let granted = try await store.requestFullAccessToEvents()
            DebugLog.log("calendar: access \(granted ? "granted" : "denied")")
            return granted
        } catch {
            DebugLog.log("calendar: access request failed: \(error)")
            return false
        }
    }

    public func currentEvent(at date: Date = Date(), lead: TimeInterval = 10 * 60) -> MeetingEvent? {
        guard hasAccess else { return nil }
        let predicate = store.predicateForEvents(
            withStart: date.addingTimeInterval(-86_400), end: date.addingTimeInterval(86_400), calendars: nil)
        let events = store.events(matching: predicate)
        let candidates = events.map { event in
            Candidate(
                start: event.startDate, end: event.endDate, isAllDay: event.isAllDay,
                declined: event.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } ?? false,
                canceled: event.status == .canceled, attendeeCount: Self.attendeeNames(of: event).count)
        }
        guard let index = Self.pick(candidates, now: date, lead: lead) else { return nil }
        let event = events[index]
        DebugLog.log("calendar: matched '\(event.title ?? "")'")
        return MeetingEvent(
            title: event.title ?? "", start: event.startDate, end: event.endDate,
            attendees: Self.attendeeNames(of: event),
            url: event.url ?? Self.firstURL(in: [event.location, event.notes]))
    }

    // MARK: - Pure helpers

    struct Candidate {
        var start: Date, end: Date
        var isAllDay = false, declined = false, canceled = false
        var attendeeCount = 0
    }

    /// Eligible: timed, not declined/canceled, start-lead <= now < end. Best: events started within the last 15 min
    /// (or not yet started) rank by nearest start, but an already-running event older than 15 min loses to any
    /// eligible one starting within lead; then nearest start, more attendees, shorter.
    static func pick(_ candidates: [Candidate], now: Date, lead: TimeInterval) -> Int? {
        let eligible = candidates.indices.filter {
            let c = candidates[$0]
            return !c.isAllDay && !c.declined && !c.canceled && c.start.addingTimeInterval(-lead) <= now && now < c.end
        }
        func key(_ i: Int) -> (Int, TimeInterval, Int, TimeInterval) {
            let c = candidates[i]
            let stale = c.start < now.addingTimeInterval(-15 * 60)  // running for >15 min
            return (stale ? 1 : 0, abs(c.start.timeIntervalSince(now)), -c.attendeeCount, c.end.timeIntervalSince(c.start))
        }
        return eligible.min { key($0) < key($1) }
    }

    static func attendeeNames(of event: EKEvent) -> [String] {
        var participants = (event.attendees ?? []).filter { !$0.isCurrentUser }
        if let organizer = event.organizer, !organizer.isCurrentUser { participants.append(organizer) }
        return dedupe(participants.compactMap { name(of: $0) })
    }

    private static func name(of p: EKParticipant) -> String? {
        if let n = p.name?.trimmingCharacters(in: .whitespaces), !n.isEmpty { return n }
        return emailLocalPart(p.url.absoluteString)
    }

    static func emailLocalPart(_ mailto: String) -> String? {
        let address = mailto.lowercased().hasPrefix("mailto:") ? String(mailto.dropFirst(7)) : mailto
        let local = address.split(separator: "@", maxSplits: 1).first.map(String.init) ?? ""
        return local.isEmpty ? nil : local
    }

    static func dedupe(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.filter { seen.insert($0.lowercased()).inserted }
    }

    static func firstURL(in texts: [String?]) -> URL? {
        for text in texts.compactMap({ $0 }) {
            guard let range = text.range(of: #"https?://[^\s<>"']+"#, options: .regularExpression) else { continue }
            let trimmed = text[range].trimmingCharacters(in: CharacterSet(charactersIn: ".,;:)]}"))
            if let url = URL(string: trimmed) { return url }
        }
        return nil
    }

    public static func selfCheck() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func c(_ startMin: Double, _ endMin: Double, _ configure: (inout Candidate) -> Void = { _ in }) -> Candidate {
            var cand = Candidate(start: now.addingTimeInterval(startMin * 60), end: now.addingTimeInterval(endMin * 60))
            configure(&cand)
            return cand
        }
        func check(_ ok: Bool, _ what: String) { precondition(ok, "CalendarContext.selfCheck failed: \(what)") }
        let lead: TimeInterval = 600
        check(pick([], now: now, lead: lead) == nil, "empty")
        check(pick([c(-5, 55) { $0.isAllDay = true }], now: now, lead: lead) == nil, "all-day ignored")
        check(pick([c(-5, 55) { $0.declined = true }], now: now, lead: lead) == nil, "declined ignored")
        check(pick([c(-5, 55) { $0.canceled = true }], now: now, lead: lead) == nil, "canceled ignored")
        check(pick([c(-60, -1)], now: now, lead: lead) == nil, "ended ignored")
        check(pick([c(-60, 0)], now: now, lead: lead) == nil, "end boundary exclusive")
        check(pick([c(11, 60)], now: now, lead: lead) == nil, "beyond lead ignored")
        check(pick([c(8, 38)], now: now, lead: lead) == 0, "starting in 8 min picked")
        // 09:58: 09:00-10:00 (58 min in) vs 10:00-10:30 (starts in 2 min) -> the 10:00 one.
        check(pick([c(-58, 2), c(2, 32)], now: now, lead: lead) == 1, "back-to-back picks next")
        check(pick([c(-5, 55), c(8, 38)], now: now, lead: lead) == 0, "recent running beats upcoming")
        check(pick([c(-50, 10), c(5, 35)], now: now, lead: lead) == 1, "stale running loses to upcoming")
        check(pick([c(-50, 10)], now: now, lead: lead) == 0, "stale running alone still picked")
        check(pick([c(-5, 55) { $0.attendeeCount = 1 }, c(5, 35) { $0.attendeeCount = 9 }, c(-4, 56)], now: now, lead: lead) == 2, "nearest first")
        check(pick([c(-5, 55) { $0.attendeeCount = 1 }, c(-5, 55) { $0.attendeeCount = 4 }], now: now, lead: lead) == 1, "more attendees")
        check(pick([c(-5, 55), c(-5, 25)], now: now, lead: lead) == 1, "shorter on tie")
        check(emailLocalPart("mailto:Jane.Doe@x.com") == "Jane.Doe", "mailto local part")
        check(dedupe(["Ana", "ana", "Bo", "Ana"]) == ["Ana", "Bo"], "dedupe keeps order")
        check(firstURL(in: [nil, "Join: https://teams.microsoft.com/l/meetup-join/abc."])?.absoluteString
              == "https://teams.microsoft.com/l/meetup-join/abc", "url from notes")
        check(firstURL(in: ["https://meet.google.com/xyz-abc", "https://other.com"])?.host == "meet.google.com", "url from location first")
        check(firstURL(in: ["no link", nil]) == nil, "no url")
        print("CalendarContext.selfCheck OK")
    }
}
