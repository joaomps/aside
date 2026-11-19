import Foundation

public struct ActionItem: Codable, Sendable, Equatable {
    public var text: String
    public var owner: String?
    public var due: String?   // "YYYY-MM-DD" or nil
    public init(text: String, owner: String? = nil, due: String? = nil) {
        self.text = text; self.owner = owner; self.due = due
    }
}

public struct MeetingSummary: Codable, Sendable, Equatable {
    public var summary: String
    public var decisions: [String]
    public var actionItems: [ActionItem]
    public init(summary: String, decisions: [String], actionItems: [ActionItem]) {
        self.summary = summary; self.decisions = decisions; self.actionItems = actionItems
    }

    private enum CodingKeys: String, CodingKey { case summary, decisions, actionItems }

    public var markdown: String {
        let dec = decisions.isEmpty ? "- None" : decisions.map { "- \($0)" }.joined(separator: "\n")
        let acts = actionItems.isEmpty ? "- None" : actionItems.map { item in
            var line = "- [ ] \(item.text)"
            if let o = item.owner, !o.isEmpty { line += " — @\(o)" }
            if let d = item.due, !d.isEmpty { line += " — due \(d)" }
            return line
        }.joined(separator: "\n")
        return "## Summary\n\(summary)\n\n## Decisions\n\(dec)\n\n## Action Items\n\(acts)"
    }
}

/// Meeting summary + action items via a local LLM on LM Studio's OpenAI-compatible API.
public struct MeetingSummarizer: Sendable {
    public let endpoint: URL
    public let model: String
    public let maxChunkChars: Int

    public init(endpoint: URL = URL(string: "http://localhost:1234/v1")!,
                model: String = "qwen/qwen3.5-9b",
                maxChunkChars: Int = 20_000) {
        self.endpoint = endpoint
        self.model = model
        self.maxChunkChars = max(1_000, maxChunkChars)
    }

    public func isAvailable() async -> Bool {
        var req = URLRequest(url: endpoint.appendingPathComponent("models"))
        req.timeoutInterval = 2
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }

    /// Chat models the server offers (OpenAI `/models`, embedding models dropped); [] if unreachable.
    public func models() async -> [String] {
        var req = URLRequest(url: endpoint.appendingPathComponent("models"))
        req.timeoutInterval = 2
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]] else { return [] }
        return list.compactMap { $0["id"] as? String }.filter { !$0.localizedCaseInsensitiveContains("embed") }
    }

    public func summarize(transcript: String, title: String) async throws -> MeetingSummary {
        let chunks = Self.chunk(transcript, maxChars: maxChunkChars)
        DebugLog.log("summary: start chars=\(transcript.count) chunks=\(chunks.count) model=\(model)")
        if chunks.count <= 1 {
            return try await complete(system: Self.systemPrompt,
                                      user: "Meeting title: \(title)\n\nTranscript:\n\(transcript)")
        }
        var partials: [MeetingSummary] = []
        for (i, c) in chunks.enumerated() {
            DebugLog.log("summary: partial \(i + 1)/\(chunks.count)")
            partials.append(try await complete(
                system: Self.systemPrompt + " This is part \(i + 1) of \(chunks.count) of a longer transcript; write partial notes for this part only.",
                user: "Meeting title: \(title)\n\nTranscript part \(i + 1)/\(chunks.count):\n\(c)"))
        }
        let enc = JSONEncoder()
        let json = partials.compactMap { try? enc.encode($0) }.compactMap { String(data: $0, encoding: .utf8) }
        var merged = try await complete(
            system: Self.systemPrompt + " You are given partial JSON notes from consecutive parts of one meeting. Merge them into one final summary: overview of 3-6 sentences, deduplicated decisions, deduplicated action items.",
            user: "Meeting title: \(title)\n\nPartial notes:\n" + json.enumerated().map { "Part \($0.offset + 1): \($0.element)" }.joined(separator: "\n"))
        var seen = Set<String>()
        merged.actionItems = merged.actionItems.filter { seen.insert($0.text.lowercased()).inserted }
        return merged
    }

    // MARK: - Request

    static let systemPrompt = """
    You are a concise meeting-notes assistant. Write the output in the same language as the transcript (it may be Portuguese or English). \
    Transcript lines look like "[HH:MM:SS] **Speaker:** text"; "You" is the app user. \
    Give a 3-6 sentence overview, the decisions made, and action items. Only include action items that were actually stated or clearly agreed. \
    owner = the speaker label or name mentioned, otherwise null. due = "YYYY-MM-DD" only if a date or deadline was said; resolve relative dates against the meeting date if the title contains one, otherwise null. \
    Respond with JSON only.
    """

    private static let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "summary": ["type": "string"],
            "decisions": ["type": "array", "items": ["type": "string"]],
            "actionItems": ["type": "array", "items": [
                "type": "object",
                "properties": [
                    "text": ["type": "string"],
                    "owner": ["type": ["string", "null"]],
                    "due": ["type": ["string", "null"]],
                ],
                "required": ["text", "owner", "due"],
                "additionalProperties": false,
            ]],
        ],
        "required": ["summary", "decisions", "actionItems"],
        "additionalProperties": false,
    ]

    private func complete(system: String, user: String) async throws -> MeetingSummary {
        let body: [String: Any] = [
            "model": model,
            "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
            "temperature": 0.2,
            "max_tokens": 8192, // reasoning models spend tokens thinking before the JSON
            "stream": false,
            "response_format": ["type": "json_schema",
                                "json_schema": ["name": "meeting_summary", "strict": true, "schema": Self.schema]],
        ]
        var req = URLRequest(url: endpoint.appendingPathComponent("chat/completions"))
        req.httpMethod = "POST"
        req.timeoutInterval = 600
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data, resp: URLResponse
        do {
            (data, resp) = try await URLSession.shared.data(for: req)
        } catch let e as URLError where [.cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .timedOut].contains(e.code) {
            throw AsideError("LM Studio not reachable at \(endpoint.absoluteString) — start the server and load \(model)")
        }
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let text = String(decoding: data.prefix(300), as: UTF8.self)
            throw AsideError("LM Studio returned HTTP \(status): \(text)")
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              // Reasoning models (Qwen3.5) on LM Studio: structured output can land in
              // `reasoning_content` with `content` empty.
              let content = [message["content"], message["reasoning_content"]].lazy
                  .compactMap({ $0 as? String }).first(where: { !$0.isEmpty }) else {
            throw AsideError("Unexpected LM Studio response: \(String(decoding: data.prefix(300), as: UTF8.self))")
        }
        return try Self.parse(content)
    }

    // MARK: - Claude CLI

    /// Same summary via the Claude Code CLI (`claude -p`, the user's own login) — the transcript
    /// leaves the device. `--safe-mode` + no tools keep the user's hooks/plugins/CLAUDE.md out of
    /// the reply. One call, no chunking (1M context). Interactive login shell: GUI apps lack the PATH to `claude` (often set only in .zshrc).
    public static func claude(transcript: String, title: String, model: String) async throws -> MeetingSummary {
        DebugLog.log("summary: claude start chars=\(transcript.count) model=\(model)")
        let schema = String(decoding: try JSONSerialization.data(withJSONObject: Self.schema), as: UTF8.self)
        let prompt = FileManager.default.temporaryDirectory.appendingPathComponent("aside-summary-\(UUID().uuidString).md")
        try Data("Meeting title: \(title)\n\nTranscript:\n\(transcript)".utf8).write(to: prompt)
        defer { try? FileManager.default.removeItem(at: prompt) }
        let args = ["-ilc", #"exec claude "$@""#, "zsh", "-p", "--safe-mode", "--tools", "", "--no-session-persistence",
                    "--output-format", "json", "--model", model, "--system-prompt", systemPrompt, "--json-schema", schema]
        let (data, status): (Data, Int32) = try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global().async {
                do {
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
                    p.arguments = args
                    p.currentDirectoryURL = FileManager.default.temporaryDirectory
                    p.standardInput = try FileHandle(forReadingFrom: prompt)
                    let out = Pipe()
                    p.standardOutput = out
                    p.standardError = FileHandle.nullDevice
                    try p.run()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 900) { if p.isRunning { p.terminate() } }
                    let d = out.fileHandleForReading.readDataToEndOfFile()
                    p.waitUntilExit()
                    cont.resume(returning: (d, p.terminationStatus))
                } catch { cont.resume(throwing: error) }
            }
        }
        // Interactive shell (.zshrc puts nvm/npm `claude` on PATH) may print banners first: JSON is the last line.
        let json = String(decoding: data, as: UTF8.self).split(separator: "\n").last { $0.hasPrefix("{") }
        guard let root = try? JSONSerialization.jsonObject(with: Data((json ?? "").utf8)) as? [String: Any] else {
            throw AsideError(status == 127 ? "claude CLI not found — install Claude Code and run `claude` once to log in"
                                           : "claude CLI exit \(status): \(String(decoding: data.prefix(300), as: UTF8.self))")
        }
        let result = root["result"] as? String ?? ""
        guard root["is_error"] as? Bool != true else { throw AsideError("claude CLI: \(result.prefix(300))") }
        DebugLog.log("summary: claude done cost=$\(root["total_cost_usd"] ?? "?") ms=\(root["duration_ms"] ?? "?")")
        return try parse(result)
    }

    // MARK: - Pure helpers

    /// Strips `<think>` blocks and code fences, then returns the first `{` … last `}` span.
    static func extractJSON(_ raw: String) -> String? {
        var s = raw
        while let open = s.range(of: "<think>") {
            if let close = s.range(of: "</think>", range: open.upperBound..<s.endIndex) {
                s.removeSubrange(open.lowerBound..<close.upperBound)
            } else {
                s.removeSubrange(open.lowerBound..<s.endIndex)
            }
        }
        if let close = s.range(of: "</think>") { s.removeSubrange(s.startIndex..<close.upperBound) }
        s = s.replacingOccurrences(of: "```json", with: "").replacingOccurrences(of: "```", with: "")
        guard let a = s.firstIndex(of: "{"), let b = s.lastIndex(of: "}"), a < b else { return nil }
        return String(s[a...b])
    }

    static func parse(_ content: String) throws -> MeetingSummary {
        guard let json = extractJSON(content),
              let s = try? JSONDecoder().decode(MeetingSummary.self, from: Data(json.utf8)) else {
            throw AsideError("Could not parse summary JSON from model output: \(content.prefix(200))")
        }
        return s
    }

    /// Splits on line boundaries into chunks of at most `maxChars` (a single longer line gets its own chunk).
    /// Joining the result with "\n" reproduces the input.
    static func chunk(_ text: String, maxChars: Int) -> [String] {
        if text.count <= maxChars { return [text] }
        var chunks: [String] = []
        var current: [Substring] = []
        var size = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let add = line.count + (current.isEmpty ? 0 : 1)
            if !current.isEmpty && size + add > maxChars {
                chunks.append(current.joined(separator: "\n"))
                current = []; size = 0
            }
            size += line.count + (current.isEmpty ? 0 : 1)
            current.append(line)
        }
        if !current.isEmpty { chunks.append(current.joined(separator: "\n")) }
        return chunks
    }

    public static func selfCheck() {
        let messy = "<think>reasoning {not json}</think>\n```json\n{\"summary\":\"S\",\"decisions\":[\"D1\"],\"actionItems\":[{\"text\":\"T\",\"owner\":\"You\",\"due\":\"2026-11-20\"},{\"text\":\"U\",\"owner\":null,\"due\":null}]}\n```\ntrailing"
        let parsed = try? parse(messy)
        precondition(parsed?.summary == "S" && parsed?.decisions == ["D1"], "summary: parse failed")
        precondition(parsed?.actionItems == [ActionItem(text: "T", owner: "You", due: "2026-11-20"), ActionItem(text: "U")],
                     "summary: action items mismatch")
        precondition(extractJSON("no json here") == nil, "summary: expected nil")
        precondition((try? parse("{oops}")) == nil, "summary: bad json should throw")

        let md = parsed!.markdown
        precondition(md == "## Summary\nS\n\n## Decisions\n- D1\n\n## Action Items\n- [ ] T — @You — due 2026-11-20\n- [ ] U", "summary: markdown \(md)")
        let empty = MeetingSummary(summary: "x", decisions: [], actionItems: []).markdown
        precondition(empty == "## Summary\nx\n\n## Decisions\n- None\n\n## Action Items\n- None", "summary: empty markdown")

        let lines = (0..<500).map { "[00:\(String(format: "%02d", $0 % 60)):00] **You:** line number \($0) " + String(repeating: "w", count: $0 % 37) }
        let text = lines.joined(separator: "\n")
        let chunks = chunk(text, maxChars: 1_000)
        precondition(chunks.count > 1, "summary: expected multiple chunks")
        precondition(chunks.allSatisfy { $0.count <= 1_000 }, "summary: chunk too large")
        precondition(chunks.joined(separator: "\n") == text, "summary: chunks lost or reordered lines")
        precondition(chunks.flatMap { $0.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) } == lines, "summary: line split mid-line")
        precondition(chunk("short", maxChars: 1_000) == ["short"], "summary: single chunk")
        print("MeetingSummarizer selfCheck OK")
    }
}
