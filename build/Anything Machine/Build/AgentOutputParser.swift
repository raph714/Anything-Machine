import Foundation

struct LogEntry: Identifiable {
    enum Kind {
        case info
        case agent
        case thinking
        case tool
        case output
        case warning
        case error
        case success
    }

    let id = UUID()
    let date = Date()
    let kind: Kind
    let text: String
    /// True when a helper agent, started by the main agent, did this rather than the main agent itself.
    let fromHelper: Bool
}

/// Tokens an agent reported for one model response.
struct AgentUsage: Equatable {
    /// Claude Code repeats a response's usage on each of its events, so totals count each message ID once.
    var messageID: String?
    /// New input, including input written to the prompt cache.
    var inputTokens: Int
    /// Input read back from the prompt cache.
    var cachedInputTokens: Int
    var outputTokens: Int
    /// The tool call that started the helper agent this response came from, or nil for the main agent.
    var helperID: String?
    /// True for a run's closing report, whose numbers are the totals for the whole run rather than one response.
    var isRunTotal = false
    /// What the run cost, as the agent reports it at the end.
    var costUSD: Double?
}

/// Turns the JSON event streams from Claude Code and Codex into readable log entries.
struct AgentOutputParser {
    let kind: AgentKind

    /// Token usage carried by an output line, if any.
    func usage(for line: String) -> AgentUsage? {
        guard let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String
        else { return nil }

        switch kind {
        case .claudeCode:
            if type == "result", let usage = json["usage"] as? [String: Any] {
                return AgentUsage(
                    messageID: nil,
                    inputTokens: (usage["input_tokens"] as? Int ?? 0) + (usage["cache_creation_input_tokens"] as? Int ?? 0),
                    cachedInputTokens: usage["cache_read_input_tokens"] as? Int ?? 0,
                    outputTokens: usage["output_tokens"] as? Int ?? 0,
                    isRunTotal: true,
                    costUSD: json["total_cost_usd"] as? Double
                )
            }
            guard type == "assistant",
                  let message = json["message"] as? [String: Any],
                  let usage = message["usage"] as? [String: Any]
            else { return nil }
            return AgentUsage(
                messageID: message["id"] as? String,
                inputTokens: (usage["input_tokens"] as? Int ?? 0) + (usage["cache_creation_input_tokens"] as? Int ?? 0),
                cachedInputTokens: usage["cache_read_input_tokens"] as? Int ?? 0,
                outputTokens: usage["output_tokens"] as? Int ?? 0,
                helperID: json["parent_tool_use_id"] as? String
            )
        case .codex:
            guard type == "turn.completed", let usage = json["usage"] as? [String: Any] else { return nil }
            let cached = usage["cached_input_tokens"] as? Int ?? 0
            return AgentUsage(
                messageID: nil,
                inputTokens: max((usage["input_tokens"] as? Int ?? 0) - cached, 0),
                cachedInputTokens: cached,
                outputTokens: (usage["output_tokens"] as? Int ?? 0) + (usage["reasoning_output_tokens"] as? Int ?? 0)
            )
        }
    }

    /// The tool call that started the helper agent an output line came from, or nil when the main agent sent it.
    /// Claude Code streams its helper agents' events alongside the main agent's and tags them with that call's ID.
    func helperID(for line: String) -> String? {
        guard kind == .claudeCode,
              let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json["parent_tool_use_id"] as? String
    }

    func entries(for line: String, channel: OutputChannel) -> [(LogEntry.Kind, String)] {
        guard channel == .stdout,
              let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String
        else {
            return line.trimmingCharacters(in: .whitespaces).isEmpty ? [] : [(.output, line)]
        }

        switch kind {
        case .claudeCode: return claudeEntries(type: type, json: json)
        case .codex: return codexEntries(type: type, json: json)
        }
    }

    /// The agent's reply when this output line carries one. Claude Code sends its final reply in the result event;
    /// Codex sends agent messages, and the last one is its final reply.
    func finalMessage(for line: String) -> String? {
        guard let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String
        else { return nil }

        switch kind {
        case .claudeCode:
            return type == "result" ? json["result"] as? String : nil
        case .codex:
            guard type == "item.completed",
                  let item = json["item"] as? [String: Any],
                  item["type"] as? String == "agent_message"
            else { return nil }
            return item["text"] as? String
        }
    }

    // MARK: Claude Code

    private func claudeEntries(type: String, json: [String: Any]) -> [(LogEntry.Kind, String)] {
        switch type {
        case "system":
            guard json["subtype"] as? String == "init" else { return [] }
            let model = (json["model"] as? String).map { " (\($0))" } ?? ""
            return [(.info, "Claude Code session started\(model)")]

        case "assistant":
            let content = (json["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            return content.compactMap { block in
                switch block["type"] as? String {
                case "text":
                    let text = (block["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    return text.isEmpty ? nil : (.agent, text)
                case "thinking":
                    let thinking = condensed(block["thinking"] as? String ?? "")
                    return thinking.isEmpty ? nil : (.thinking, truncate(thinking, limit: 320))
                case "tool_use":
                    return (.tool, describeTool(block["name"] as? String ?? "Tool", block["input"] as? [String: Any] ?? [:]))
                default:
                    return nil
                }
            }

        case "user":
            let content = (json["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            return content.compactMap { block in
                guard block["type"] as? String == "tool_result" else { return nil }
                let text = (block["content"] as? String)
                    ?? (block["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n")
                    ?? ""
                if block["is_error"] as? Bool == true {
                    return (.warning, "→ failed: \(firstLine(text))")
                }
                // What came back is added to the conversation and re-read on every later step, so its size matters.
                let lines = text.split(whereSeparator: \.isNewline).count
                let tokens = text.count / 4
                return (.output, "→ \(lines) \(lines == 1 ? "line" : "lines"), about \(tokens < 1000 ? "\(tokens)" : "\(tokens / 1000)K") tokens")
            }

        case "result":
            let isError = json["is_error"] as? Bool ?? false
            var parts: [String] = []
            if let ms = json["duration_ms"] as? Double { parts.append("\(Int(ms / 1000))s") }
            if let turns = json["num_turns"] as? Int { parts.append("\(turns) turns") }
            if let cost = json["total_cost_usd"] as? Double { parts.append(String(format: "$%.2f", cost)) }
            let stats = parts.isEmpty ? "" : " (\(parts.joined(separator: ", ")))"
            if isError {
                let message = (json["result"] as? String) ?? (json["subtype"] as? String) ?? "unknown error"
                return [(.error, "Claude Code stopped with an error\(stats): \(message)")]
            }
            return [(.info, "Claude Code finished\(stats)")]

        default:
            return []
        }
    }

    /// Says exactly what a tool call is asking for, so a slow run's shape is visible in the log.
    private func describeTool(_ name: String, _ input: [String: Any]) -> String {
        let file = (input["file_path"] as? String).map { ($0 as NSString).lastPathComponent }
        var detail: String?

        switch name {
        case "Read":
            let range: String
            if let offset = input["offset"] as? Int, let limit = input["limit"] as? Int {
                range = " (lines \(offset)–\(offset + limit))"
            } else if let limit = input["limit"] as? Int {
                range = " (first \(limit) lines)"
            } else {
                range = " (whole file)"
            }
            detail = file.map { $0 + range }
        case "Grep":
            let pattern = input["pattern"] as? String ?? ""
            let scope = (input["glob"] as? String) ?? (input["path"] as? String).map { ($0 as NSString).lastPathComponent }
            detail = scope.map { "\(pattern) in \($0)" } ?? pattern
        case "Glob":
            detail = input["pattern"] as? String
        case "Edit":
            let old = (input["old_string"] as? String)?.count ?? 0
            let new = (input["new_string"] as? String)?.count ?? 0
            detail = file.map { "\($0) (\(old) → \(new) characters)" }
        case "Write":
            let size = (input["content"] as? String)?.count ?? 0
            detail = file.map { "\($0) (\(size) characters)" }
        default:
            detail = (input["command"] as? String)
                ?? file
                ?? (input["pattern"] as? String)
                ?? (input["description"] as? String)
        }
        return truncate(detail.map { "\(name): \($0)" } ?? name)
    }

    // MARK: Codex

    private func codexEntries(type: String, json: [String: Any]) -> [(LogEntry.Kind, String)] {
        switch type {
        case "thread.started":
            return [(.info, "Codex session started")]

        case "item.completed":
            guard let item = json["item"] as? [String: Any] else { return [] }
            switch item["type"] as? String {
            case "agent_message":
                let text = (item["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? [] : [(.agent, text)]
            case "command_execution":
                let command = (item["command"] as? String)
                    ?? (item["command"] as? [String])?.joined(separator: " ")
                    ?? "command"
                let exit = (item["exit_code"] as? Int).map { " (exit \($0))" } ?? ""
                return [(.tool, truncate("$ \(command)\(exit)"))]
            case "file_change":
                let paths = (item["changes"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
                return [(.tool, truncate("Edited \(paths.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))"))]
            case "reasoning":
                let summary = (item["text"] as? String)
                    ?? (item["summary"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: " ")
                    ?? ""
                let thinking = condensed(summary)
                return thinking.isEmpty ? [] : [(.thinking, truncate(thinking, limit: 320))]
            default:
                return []
            }

        case "turn.completed":
            guard let usage = json["usage"] as? [String: Any] else { return [(.info, "Codex finished")] }
            let input = usage["input_tokens"] as? Int ?? 0
            let output = usage["output_tokens"] as? Int ?? 0
            return [(.info, "Codex finished (\(input) input tokens, \(output) output tokens)")]

        case "turn.failed", "error":
            let message = (json["message"] as? String)
                ?? ((json["error"] as? [String: Any])?["message"] as? String)
                ?? "unknown error"
            return [(.error, "Codex error: \(message)")]

        default:
            return []
        }
    }

    // MARK: Helpers

    /// Reasoning arrives as paragraphs; the log shows it as one line.
    private func condensed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func firstLine(_ text: String) -> String {
        truncate(text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text)
    }

    private func truncate(_ text: String, limit: Int = 240) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }
}
