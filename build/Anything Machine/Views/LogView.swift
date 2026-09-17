import SwiftUI

struct LogView: View {
    let build: BuildSystem

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Log")
                    .font(.headline)
                if build.isBusy {
                    ProgressView()
                        .controlSize(.mini)
                }
                if let stats = build.runStats {
                    // Ticks every second so the elapsed time stays current while an agent works.
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(stats.summary(now: context.date))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .help("Tool calls, tokens and time for the current or last agent operation. Cached tokens are the conversation re-read on each step.")
                    }
                }
                Spacer()
                Button {
                    build.clearLog()
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .disabled(build.log.isEmpty)
                .help("Clear Log")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Divider()

            if build.log.isEmpty {
                Text("Build output appears here.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(build.log) { entry in
                                LogRow(entry: entry)
                                    .id(entry.id)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onChange(of: build.log.last?.id) { _, id in
                        if let id {
                            proxy.scrollTo(id, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .background(.background)
    }
}

private struct LogRow: View {
    let entry: LogEntry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(color)
                .frame(width: 14)
            Text(entry.text)
                .font(font)
                .foregroundStyle(entry.kind == .tool || entry.kind == .info || entry.kind == .thinking ? .secondary : .primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        // A helper agent's work sits indented under the tool call that started it.
        .padding(.leading, entry.fromHelper ? 22 : 0)
        .help(entry.fromHelper ? "Done by a helper agent the main agent started" : "")
    }

    private var font: Font {
        switch entry.kind {
        case .output: .system(.callout, design: .monospaced)
        case .thinking: .callout.italic()
        default: .callout
        }
    }

    private var symbol: String {
        switch entry.kind {
        case .info: "info.circle"
        case .agent: "sparkle"
        case .thinking: "brain"
        case .tool: "wrench.and.screwdriver"
        case .output: "chevron.right"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        case .success: "checkmark.circle.fill"
        }
    }

    private var color: Color {
        switch entry.kind {
        case .info, .tool, .output, .thinking: .secondary
        case .agent: .purple
        case .warning: .orange
        case .error: .red
        case .success: .green
        }
    }
}
