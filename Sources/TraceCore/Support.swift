import Foundation

/// Lightweight error with a readable message (mirrors AudioCap's `String: LocalizedError`).
public struct TraceError: Error, CustomStringConvertible, LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
    public var errorDescription: String? { message }
}

/// Tagged diagnostic log to /tmp/traceclone.log (grep prefixes: tap: mic: asr: diarize: keymoment:).
/// Mirrors Workbench's `/tmp/workbench.log` convention so behaviour is verifiable without UI poking.
public enum DebugLog {
    private static let url = URL(fileURLWithPath: "/tmp/traceclone.log")
    private static let queue = DispatchQueue(label: "trace.debuglog")

    public static func log(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        queue.async {
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                handle.seekToEndOfFile()
                handle.write(data)
            } else {
                try? data.write(to: url)
            }
        }
    }
}
