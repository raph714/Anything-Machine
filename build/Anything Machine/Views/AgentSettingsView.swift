import SwiftUI

/// Project settings for which agent builds, plus the state of agents on this Mac.
struct AgentSettingsView: View {
    let project: Project
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Build This Project With") {
                    Picker("Agent", selection: Binding(get: { project.state.agent }, set: { project.setAgent($0) })) {
                        ForEach(AgentKind.allCases) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                    .pickerStyle(.radioGroup)

                    Toggle(isOn: Binding(get: { project.state.agentCanRunCommands }, set: { project.setAgentCanRunCommands($0) })) {
                        Text("Let the agent run commands")
                        Text("Needed to compile, test and install dependencies. Codex always runs commands inside its own workspace sandbox.")
                    }
                }

                Section("Specs") {
                    Toggle(isOn: Binding(get: { project.state.specsNeedApproval }, set: { project.setSpecsNeedApproval($0) })) {
                        Text("Read each spec before it's built")
                        Text("A build stops after working out what the changed lines mean, and waits for you to accept. Off by default: the spec is in the inspector to read whenever you want, and a wrong reading shows up as a bug.")
                    }
                }

                AgentsSection()
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 520, height: 460)
    }
}

/// Installed agents and their sign-in state, with buttons to fix what's missing.
struct AgentsSection: View {
    private let center = AgentCenter.shared

    var body: some View {
        Section {
            ForEach(AgentKind.allCases) { kind in
                AgentStatusRow(kind: kind, status: center.status(of: kind), isChecking: center.isChecking)
            }
        } header: {
            HStack {
                Text("Agents on This Mac")
                Spacer()
                Button("Check Again") {
                    Task { await center.refresh() }
                }
                .disabled(center.isChecking)
            }
        }
        .task { await center.refreshIfNeeded() }
    }
}

private struct AgentStatusRow: View {
    let kind: AgentKind
    let status: AgentStatus?
    let isChecking: Bool

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(color)
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.displayName)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
            if let status, !isChecking {
                if !status.isInstalled {
                    Button("Install…") { AgentCenter.runInTerminal(kind.installCommand) }
                        .help(kind.installCommand)
                } else if status.signedIn != true {
                    Button("Sign In…") { AgentCenter.runInTerminal(kind.signInCommand) }
                        .help(kind.signInCommand)
                } else {
                    Button("Disconnect") { Task { await AgentCenter.shared.disconnect(kind) } }
                        .help("Discards the current credentials, so you can sign in again")
                }
            }
        }
    }

    private var color: Color {
        guard let status else { return .gray }
        if status.isReady { return .green }
        return status.isInstalled ? .orange : .red
    }

    private var detail: String {
        guard let status else { return isChecking ? "Checking…" : "Not checked" }
        var parts: [String] = []
        if let version = status.version { parts.append(version) }
        if let text = status.detail { parts.append(text) }
        if let path = status.executable?.path { parts.append(path) }
        return parts.joined(separator: " · ")
    }
}
