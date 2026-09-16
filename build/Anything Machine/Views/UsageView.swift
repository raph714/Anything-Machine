import SwiftUI

/// Where the tokens went: every saved agent run, and what made each one expensive.
struct UsageView: View {
    let project: Project
    @Environment(\.dismiss) private var dismiss

    @State private var runs: [RunLog] = []
    @State private var selection: RunLog.ID?

    private var selected: RunLog? {
        runs.first { $0.id == selection } ?? runs.first
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                runList
                    .frame(width: 260)
                Divider()
                if let selected {
                    RunDetail(run: selected)
                } else {
                    ContentUnavailableView("No Runs Yet", systemImage: "chart.bar", description: Text("Agent runs show up here after a build, check or verification."))
                }
            }
            Divider()
            HStack {
                Button("Show Logs in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([project.logsURL])
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 880, height: 560)
        .task { runs = UsageReport.runs(in: project.logsURL) }
    }

    private var header: some View {
        let tokens = runs.reduce(0) { $0 + $1.totalTokens }
        let cached = runs.reduce(0) { $0 + $1.cachedInputTokens }
        let cost = runs.compactMap(\.costUSD).reduce(0, +)

        return HStack(spacing: 16) {
            Text("Usage")
                .font(.title3.bold())
            Text("\(runs.count) runs · \(RunStats.compact(tokens)) tokens · \(RunStats.compact(cached)) of them re-read context")
                .foregroundStyle(.secondary)
            Spacer()
            if cost > 0 {
                Text(cost, format: .currency(code: "USD"))
                    .monospacedDigit()
            }
        }
        .padding(12)
    }

    private var runList: some View {
        List(runs, selection: $selection) { run in
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(run.kind.label)
                        .font(.headline)
                    Spacer()
                    if let cost = run.costUSD {
                        Text(cost, format: .currency(code: "USD"))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Text("\(RunStats.compact(run.totalTokens)) tokens · \(run.turns) turns · \(run.totalToolCalls) tools")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let date = run.date {
                    Text(date, format: .dateTime.month().day().hour().minute())
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .tag(run.id)
        }
    }
}

/// What one run spent, and on what.
private struct RunDetail: View {
    let run: RunLog

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                summary
                contextGrowth
                breakdown
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(run.kind.label) · \(run.id)")
                .font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 4) {
                GridRow {
                    Text("Re-read context").foregroundStyle(.secondary)
                    Text(RunStats.compact(run.cachedInputTokens)).monospacedDigit()
                    Text(share(run.cachedInputTokens)).foregroundStyle(.secondary)
                }
                GridRow {
                    Text("New input").foregroundStyle(.secondary)
                    Text(RunStats.compact(run.newInputTokens)).monospacedDigit()
                    Text(share(run.newInputTokens)).foregroundStyle(.secondary)
                }
                GridRow {
                    Text("Written by the agent").foregroundStyle(.secondary)
                    Text(RunStats.compact(run.outputTokens)).monospacedDigit()
                    Text(share(run.outputTokens)).foregroundStyle(.secondary)
                }
                GridRow {
                    Text("Turns").foregroundStyle(.secondary)
                    Text("\(run.turns)").monospacedDigit()
                    Text("largest context \(RunStats.compact(run.largestContext))").foregroundStyle(.secondary)
                }
                if let seconds = run.durationSeconds {
                    GridRow {
                        Text("Took").foregroundStyle(.secondary)
                        Text(RunStats.duration(seconds)).monospacedDigit()
                        Text(run.promptCharacters > 0 ? "prompt \(RunStats.compact(run.promptCharacters / 4)) tokens" : "")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .font(.callout)
        }
    }

    /// Every turn re-reads the conversation so far, so a run's cost is the area under this line.
    private var contextGrowth: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Conversation size at each turn")
                .font(.subheadline.weight(.semibold))
            if run.contextPerTurn.isEmpty {
                Text("No turns recorded.").foregroundStyle(.secondary)
            } else {
                let peak = max(run.largestContext, 1)
                HStack(alignment: .bottom, spacing: 2) {
                    ForEach(Array(run.contextPerTurn.enumerated()), id: \.offset) { _, size in
                        Capsule()
                            .fill(Color.accentColor.opacity(0.7))
                            .frame(height: max(3, 90 * Double(size) / Double(peak)))
                            .help("\(RunStats.compact(size)) tokens")
                    }
                }
                .frame(height: 90)
                Text("Each turn carries everything before it. \(run.turns) turns peaking at \(RunStats.compact(run.largestContext)) tokens adds up to \(RunStats.compact(run.cachedInputTokens + run.newInputTokens)) read.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var breakdown: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !run.toolCalls.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Tool calls")
                        .font(.subheadline.weight(.semibold))
                    ForEach(run.toolCalls.sorted { $0.value > $1.value }, id: \.key) { tool, count in
                        Text("\(count) × \(tool)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Text("\(RunStats.compact(run.toolResultCharacters / 4)) tokens of tool output came back into the conversation.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if !run.repeatedReads.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Files read more than once")
                        .font(.subheadline.weight(.semibold))
                    ForEach(run.repeatedReads, id: \.file) { entry in
                        Text("\(entry.count) × \(entry.file)")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                    Text("Each re-read adds the file to the conversation again, and every later turn carries it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func share(_ tokens: Int) -> String {
        let total = max(run.totalTokens, 1)
        return "\(Int((Double(tokens) / Double(total) * 100).rounded()))%"
    }
}
