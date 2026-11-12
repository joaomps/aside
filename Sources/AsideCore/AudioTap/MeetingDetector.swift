import AppKit
import ApplicationServices
import AudioToolbox
import CoreAudio

public struct AudioProcess: Sendable, Equatable {
    public let objectID: AudioObjectID
    public let pid: pid_t
    public let bundleID: String
    public let isRunningInput: Bool
    public let isRunningOutput: Bool

    public init(objectID: AudioObjectID, pid: pid_t, bundleID: String, isRunningInput: Bool, isRunningOutput: Bool) {
        self.objectID = objectID
        self.pid = pid
        self.bundleID = bundleID
        self.isRunningInput = isRunningInput
        self.isRunningOutput = isRunningOutput
    }
}

public struct DetectedMeeting: Sendable, Equatable {
    public let app: String          // "Microsoft Teams" | "Google Meet"
    public let host: String         // "Teams" | "Chrome" | "Arc" | "Safari"
    public let bundlePrefixes: [String]

    public init(app: String, host: String, bundlePrefixes: [String]) {
        self.app = app
        self.host = host
        self.bundlePrefixes = bundlePrefixes
    }
}

/// Pure debounce: a meeting is reported after 2 consecutive polls, cleared after 3 consecutive misses.
struct MeetingDebounce {
    private(set) var reported: DetectedMeeting?
    private var candidate: DetectedMeeting?
    private var hits = 0
    private var misses = 0

    /// Feed one poll result; returns true when `reported` changed.
    mutating func feed(_ meeting: DetectedMeeting?) -> Bool {
        guard let meeting else {
            candidate = nil
            hits = 0
            misses += 1
            guard misses >= 3, reported != nil else { return false }
            reported = nil
            return true
        }
        misses = 0
        hits = (meeting == candidate) ? hits + 1 : 1
        candidate = meeting
        guard hits >= 2, meeting != reported else { return false }
        reported = meeting
        return true
    }
}

public final class MeetingDetector {
    public var onChange: ((DetectedMeeting?) -> Void)?
    public private(set) var current: DetectedMeeting?

    private let pollInterval: TimeInterval
    private var timer: Timer?
    private var debounce = MeetingDebounce()

    public init(pollInterval: TimeInterval = 2) {
        self.pollInterval = pollInterval
    }

    public func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        poll()
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        debounce = MeetingDebounce()
        guard current != nil else { return }
        current = nil
        onChange?(nil)
    }

    private func poll() {
        let found = Self.classify(Self.audioProcesses(), windowTitles: Self.windowTitles(forAppBundleID:))
        guard debounce.feed(found) else { return }
        current = debounce.reported
        DebugLog.log("detect: meeting -> \(current.map { "\($0.app) in \($0.host)" } ?? "none")")
        onChange?(current)
    }

    // MARK: - Core Audio process list

    public static func audioProcesses() -> [AudioProcess] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(.system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: .unknown, count: Int(size) / MemoryLayout<AudioObjectID>.stride)
        guard AudioObjectGetPropertyData(.system, &address, 0, nil, &size, &ids) == noErr else { return [] }

        let ownPID = getpid()
        return ids.compactMap { id -> AudioProcess? in
            guard id.isValid,
                  let pid: pid_t = try? id.read(kAudioProcessPropertyPID, defaultValue: pid_t(-1)),
                  pid != ownPID,
                  let bundleID = try? id.readString(kAudioProcessPropertyBundleID), !bundleID.isEmpty
            else { return nil }
            let input: UInt32 = (try? id.read(kAudioProcessPropertyIsRunningInput, defaultValue: UInt32(0))) ?? 0
            let output: UInt32 = (try? id.read(kAudioProcessPropertyIsRunningOutput, defaultValue: UInt32(0))) ?? 0
            return AudioProcess(objectID: id, pid: pid, bundleID: bundleID,
                                isRunningInput: input != 0, isRunningOutput: output != 0)
        }
    }

    public static func processObjects(matching bundlePrefixes: [String]) -> [AudioObjectID] {
        audioProcesses()
            .filter { p in bundlePrefixes.contains { hasPrefixCI(p.bundleID, $0) } }
            .map(\.objectID)
    }

    // MARK: - Classification

    private struct Browser {
        let host: String
        let appID: String
        let audioPrefixes: [String]
    }

    private static let browsers = [
        Browser(host: "Chrome", appID: "com.google.Chrome", audioPrefixes: ["com.google.Chrome"]),
        Browser(host: "Arc", appID: "company.thebrowser.Browser", audioPrefixes: ["company.thebrowser.Browser"]),
        // Safari audio runs in WebKit GPU/WebContent processes.
        Browser(host: "Safari", appID: "com.apple.Safari", audioPrefixes: ["com.apple.WebKit", "com.apple.Safari"]),
    ]

    public static func classify(_ processes: [AudioProcess],
                                windowTitles: (_ appBundleID: String) -> [String]) -> DetectedMeeting? {
        let teams = "com.microsoft.teams"
        if processes.contains(where: { $0.isRunningInput && hasPrefixCI($0.bundleID, teams) }) {
            return DetectedMeeting(app: "Microsoft Teams", host: "Teams", bundlePrefixes: [teams])
        }
        for b in browsers {
            guard processes.contains(where: { p in p.isRunningInput && b.audioPrefixes.contains { hasPrefixCI(p.bundleID, $0) } })
            else { continue }
            if windowTitles(b.appID).contains(where: isMeetTitle) {
                return DetectedMeeting(app: "Google Meet", host: b.host, bundlePrefixes: b.audioPrefixes)
            }
        }
        return nil
    }

    /// Bundle ids are not consistently cased (Arc helpers are `company.thebrowser.browser.helper`).
    static func hasPrefixCI(_ s: String, _ prefix: String) -> Bool {
        s.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil
    }

    static func isMeetTitle(_ t: String) -> Bool {
        t.hasPrefix("Meet - ") || t.hasPrefix("Meet \u{2013} ") || t.contains("meet.google.com") || t.hasSuffix(" - Google Meet")
    }

    /// Window titles via Accessibility. Only the active tab's title per window is visible. Returns [] without permission.
    public static func windowTitles(forAppBundleID bundleID: String) -> [String] {
        guard AXIsProcessTrusted() else { return [] }
        var titles: [String] = []
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) {
            let element = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(element, 0.5)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success,
                  let windows = value as? [AXUIElement] else { continue }
            for w in windows {
                var title: CFTypeRef?
                if AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &title) == .success,
                   let s = title as? String { titles.append(s) }
            }
        }
        return titles
    }

    // MARK: - Self check

    public static func selfCheck() {
        func p(_ id: String, input: Bool = true) -> AudioProcess {
            AudioProcess(objectID: 1, pid: 1, bundleID: id, isRunningInput: input, isRunningOutput: true)
        }
        func titles(_ map: [String: [String]]) -> (String) -> [String] { { map[$0] ?? [] } }
        let meet = ["Meet - abc-defg-hij"]
        let c = classify

        precondition(c([p("com.microsoft.teams2.helper")], titles([:]))?.host == "Teams", "teams input")
        precondition(c([p("com.microsoft.teams2", input: false)], titles([:])) == nil, "teams output-only")
        let chrome = c([p("com.google.Chrome.helper")], titles(["com.google.Chrome": meet]))
        precondition(chrome?.app == "Google Meet" && chrome?.host == "Chrome", "chrome meet")
        precondition(c([p("com.google.Chrome.helper")], titles(["com.google.Chrome": ["YouTube"]])) == nil, "chrome no meet")
        let safari = c([p("com.apple.WebKit.GPU")], titles(["com.apple.Safari": ["x - Google Meet"]]))
        precondition(safari?.host == "Safari" && safari?.bundlePrefixes == ["com.apple.WebKit", "com.apple.Safari"], "safari meet")
        let arc = c([p("company.thebrowser.browser.helper")], titles(["company.thebrowser.Browser": ["https://meet.google.com/x"]]))
        precondition(arc?.host == "Arc", "arc meet")

        let a = DetectedMeeting(app: "Microsoft Teams", host: "Teams", bundlePrefixes: ["com.microsoft.teams"])
        let b = DetectedMeeting(app: "Google Meet", host: "Chrome", bundlePrefixes: ["com.google.Chrome"])
        var d = MeetingDebounce()
        precondition(!d.feed(a) && d.reported == nil, "needs 2 hits")
        precondition(d.feed(a) && d.reported == a, "reported after 2")
        precondition(!d.feed(a), "no repeat")
        precondition(!d.feed(nil) && !d.feed(nil) && d.reported == a, "2 misses keep")
        precondition(!d.feed(a) && !d.feed(nil) && !d.feed(nil) && d.reported == a, "hit resets misses")
        precondition(d.feed(nil) && d.reported == nil, "3 misses clear")
        precondition(!d.feed(a) && !d.feed(nil) && !d.feed(a), "flaky not reported")
        precondition(d.feed(a) && d.reported == a, "reported again")
        precondition(!d.feed(b) && d.reported == a, "switch needs 2")
        precondition(d.feed(b) && d.reported == b, "switch reported")
        DebugLog.log("detect: selfCheck ok")
    }
}
