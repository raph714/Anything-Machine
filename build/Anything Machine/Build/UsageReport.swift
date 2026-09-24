import Foundation

/// What one agent run cost, read back from the raw output saved in `.anything/logs`.
struct RunLog: Identifiable, Equatable {
    enum Kind: String {
        case build
        case report
        case spec
        case compare
        case delete
        case verify
        case check
        case importing
        case expand
        case unknown

        var label: String {
            switch self {
            case .build: "Build"
            case .report: "Build Report"
            case .spec: "Spec"
            case .compare: "Compare Readings"
            case .delete: "Delete Old Code"
            case .verify: "Verify"
            case .check: "Check"
            case .importing: "Import"
            case .expand: "Expand"
            case .unknown: "Run"
            }
        }
    }

    /// The log's name, like `build-20260915-201527`.
    let id: String
    let kind: Kind
    let date: Date?
    var turns = 0
    var toolCalls: [String: Int] = [:]
    /// Input tokens that had to be read fresh, including what was written to the prompt cache.
    var newInputTokens = 0
    /// Input tokens read back from the cache: the conversation so far, re-read on every turn.
    var cachedInputTokens = 0
    var outputTokens = 0
    var costUSD: Double?
    var durationSeconds: Double?
    /// The conversation's size at each turn, in tokens.
    var contextPerTurn: [Int] = []
    /// Files the agent read, and how many times.
    var reads: [String: Int] = [:]
    /// Characters of tool output fed back into the conversation.
    var toolResultCharacters = 0
    /// The prompt the app sent, in characters.
    var promptCharacters = 0

    var totalToolCalls: Int { toolCalls.values.reduce(0, +) }
    var totalTokens: Int { newInputTokens + cachedInputTokens + outputTokens }
    var largestContext: Int { contextPerTurn.max() ?? 0 }

    /// Files read more than once in the same run, worst first.
    var repeatedReads: [(file: String, count: Int)] {
        reads.filter { $0.value > 1 }
            .map { (($0.key as NSString).lastPathComponent, $0.value) }
            .sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }
    }
}

/// Reads the raw agent output saved with every run and works out where the tokens went.
enum UsageReport {
    static func runs(in logsURL: URL, limit: Int = 40) -> [RunLog] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: logsURL.path)) ?? [])
            .filter { $0.hasSuffix("-output.jsonl") }
            .sorted(by: >)
            .prefix(limit)

        return names.compactMap { name in
            let base = String(name.dropLast("-output.jsonl".count))
            guard let contents = try? String(contentsOf: logsURL.appending(path: name), encoding: .utf8) else { return nil }
            var run = parse(name: base, contents: contents)
            if let prompt = try? String(contentsOf: logsURL.appending(path: "\(base)-prompt.md"), encoding: .utf8) {
                run.promptCharacters = prompt.count
            }
            return run
        }
    }

    static func parse(name: String, contents: String) -> RunLog {
        var run = RunLog(id: name, kind: kind(of: name), date: date(in: name))
        // An agent repeats a response's usage on each of its events, with the final numbers last.
        var usageByMessage: [String: (new: Int, cached: Int, out: Int)] = [:]
        var order: [String] = []
        var totals: (new: Int, cached: Int, out: Int)?

        for line in contents.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = event["type"] as? String
            else { continue }

            switch type {
            case "assistant":
                guard let message = event["message"] as? [String: Any] else { break }
                if let usage = message["usage"] as? [String: Any], let id = message["id"] as? String {
                    if usageByMessage[id] == nil { order.append(id) }
                    usageByMessage[id] = (
                        (usage["input_tokens"] as? Int ?? 0) + (usage["cache_creation_input_tokens"] as? Int ?? 0),
                        usage["cache_read_input_tokens"] as? Int ?? 0,
                        usage["output_tokens"] as? Int ?? 0
                    )
                }
                for block in (message["content"] as? [[String: Any]] ?? []) where block["type"] as? String == "tool_use" {
                    let tool = block["name"] as? String ?? "Tool"
                    run.toolCalls[tool, default: 0] += 1
                    if tool == "Read", let path = (block["input"] as? [String: Any])?["file_path"] as? String {
                        run.reads[path, default: 0] += 1
                    }
                }

            case "user":
                for block in ((event["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []) {
                    guard block["type"] as? String == "tool_result" else { continue }
                    if let text = block["content"] as? String {
                        run.toolResultCharacters += text.count
                    } else if let parts = block["content"] as? [[String: Any]] {
                        run.toolResultCharacters += parts.compactMap { $0["text"] as? String }.reduce(0) { $0 + $1.count }
                    }
                }

            case "result":
                run.costUSD = event["total_cost_usd"] as? Double
                if let ms = event["duration_ms"] as? Double { run.durationSeconds = ms / 1000 }
                // The final report carries the run's real totals. The per-response events undercount what was written.
                if let usage = event["usage"] as? [String: Any] {
                    totals = (
                        (usage["input_tokens"] as? Int ?? 0) + (usage["cache_creation_input_tokens"] as? Int ?? 0),
                        usage["cache_read_input_tokens"] as? Int ?? 0,
                        usage["output_tokens"] as? Int ?? 0
                    )
                }

            // Codex
            case "item.completed":
                guard let item = event["item"] as? [String: Any] else { break }
                switch item["type"] as? String {
                case "command_execution": run.toolCalls["Command", default: 0] += 1
                case "file_change": run.toolCalls["Edit", default: 0] += 1
                default: break
                }

            case "turn.completed":
                guard let usage = event["usage"] as? [String: Any] else { break }
                let cached = usage["cached_input_tokens"] as? Int ?? 0
                let id = "turn-\(order.count)"
                order.append(id)
                usageByMessage[id] = (
                    max((usage["input_tokens"] as? Int ?? 0) - cached, 0),
                    cached,
                    (usage["output_tokens"] as? Int ?? 0) + (usage["reasoning_output_tokens"] as? Int ?? 0)
                )

            default:
                break
            }
        }

        for id in order {
            guard let usage = usageByMessage[id] else { continue }
            run.turns += 1
            run.newInputTokens += usage.new
            run.cachedInputTokens += usage.cached
            run.outputTokens += usage.out
            run.contextPerTurn.append(usage.new + usage.cached)
        }
        if let totals {
            run.newInputTokens = totals.new
            run.cachedInputTokens = totals.cached
            run.outputTokens = totals.out
        }
        return run
    }

    private static func kind(of name: String) -> RunLog.Kind {
        switch name.split(separator: "-").first.map(String.init) {
        case "build": .build
        case "report": .report
        case "spec": .spec
        case "compare": .compare
        case "delete": .delete
        case "verify": .verify
        case "check": .check
        case "import": .importing
        case "expand": .expand
        default: .unknown
        }
    }

    private static func date(in name: String) -> Date? {
        let parts = name.split(separator: "-")
        guard parts.count >= 3 else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.date(from: "\(parts[1])-\(parts[2])")
    }
}
