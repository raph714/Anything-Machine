import AppKit
import Foundation
import Observation

/// The local coding agents that do the AI work. They run with the user's own sign-in.
nonisolated enum AgentKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case claudeCode
    case codex

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        }
    }

    /// The agent new projects start with: whichever one the person chose most recently.
    static var preferred: AgentKind {
        get { UserDefaults.standard.string(forKey: "preferredAgent").flatMap(AgentKind.init(rawValue:)) ?? .claudeCode }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "preferredAgent") }
    }

    var executableName: String {
        switch self {
        case .claudeCode: "claude"
        case .codex: "codex"
        }
    }

    var installCommand: String {
        switch self {
        case .claudeCode: "curl -fsSL https://claude.ai/install.sh | bash"
        case .codex: "npm install -g @openai/codex"
        }
    }

    var signInCommand: String {
        switch self {
        case .claudeCode: "claude auth login"
        case .codex: "codex login"
        }
    }

    /// Arguments that discard the agent's stored credentials.
    var signOutArguments: [String] {
        switch self {
        case .claudeCode: ["auth", "logout"]
        case .codex: ["logout"]
        }
    }

    /// Copies of the agent that ship inside desktop apps, for people who never installed the CLI.
    var bundledPaths: [String] {
        switch self {
        case .claudeCode: []
        case .codex: [
            "/Applications/Codex.app/Contents/Resources/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex",
        ]
        }
    }

    /// Finds the agent on the shell PATH, or bundled inside a desktop app.
    func locate(in environment: [String: String]) -> URL? {
        if let url = ShellEnvironment.find(executableName, in: environment) { return url }
        return bundledPaths
            .map { URL(fileURLWithPath: $0) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Arguments for a non-interactive run. The prompt is sent on stdin.
    /// `additionalDirectories` are folders outside the working directory the agent may also use.
    /// Without `allowsHelpers`, Claude Code can't hand work to a helper agent, which skims files on a smaller model.
    /// `systemPromptFile` is appended to Claude Code's system prompt. Codex has no equivalent, so its caller puts that text in the prompt.
    /// `deniedTools` are Claude Code permission rules, like `Bash(git:*)`, that the run can't use. Codex has no equivalent.
    /// `model` names a model for this run, like `haiku`. Without one the run uses whatever the agent is set to.
    func arguments(workingDirectory: URL, additionalDirectories: [URL], access: AgentAccess, effort: AgentEffort = .standard, allowsHelpers: Bool = true, systemPromptFile: URL? = nil, deniedTools: [String] = [], model: String? = nil) -> [String] {
        var extraDirectories = additionalDirectories.flatMap { ["--add-dir", $0.path] }
        if let systemPromptFile, self == .claudeCode {
            extraDirectories += ["--append-system-prompt-file", systemPromptFile.path]
        }
        if let model, !model.isEmpty {
            extraDirectories += self == .claudeCode ? ["--model", model] : ["-m", model]
        }
        if effort == .low {
            // Less reasoning per step. Reviews and checks don't need the depth a build does.
            extraDirectories += self == .claudeCode ? ["--effort", "low"] : ["-c", "model_reasoning_effort=low"]
        }
        switch self {
        case .claudeCode:
            switch access {
            case .readOnly:
                // Only reading tools exist in this session, so nothing can be written or run.
                return [
                    "-p",
                    "--output-format", "stream-json",
                    "--verbose",
                    "--no-session-persistence",
                    "--permission-mode", "default",
                ] + extraDirectories + [
                    "--tools", "Read,Glob,Grep",
                ]
            case .edit(let canRunCommands):
                let tools = canRunCommands ? "Read Write Edit Glob Grep Bash" : "Read Write Edit Glob Grep"
                // Allowed tools only skip the permission prompt; a tool has to be disallowed to keep it out of the session.
                // The helper tool is named Agent in tool calls and Task in the session's tool list.
                // Each rule is its own argument, so paths with spaces stay whole.
                let blocked = (allowsHelpers ? [] : ["Agent", "Task"]) + deniedTools
                return [
                    "-p",
                    "--output-format", "stream-json",
                    "--verbose",
                    // The app keeps its own log of every run. A saved session would be one more copy of the code it read.
                    "--no-session-persistence",
                    "--permission-mode", "acceptEdits",
                ] + extraDirectories + [
                    "--allowedTools", tools,
                ] + (blocked.isEmpty ? [] : ["--disallowedTools"] + blocked)
            }
        case .codex:
            return [
                "exec",
                "--json",
                "--skip-git-repo-check",
                "--sandbox", access == .readOnly ? "read-only" : "workspace-write",
                "--cd", workingDirectory.path,
            ] + extraDirectories + [
                "-",
            ]
        }
    }
}

/// How much reasoning an agent run should spend.
nonisolated enum AgentEffort: Equatable, Sendable {
    /// The agent's own default. Used for builds and imports.
    case standard
    /// Used for checks and code-review verification.
    case low
}

/// What an agent run is allowed to do.
nonisolated enum AgentAccess: Equatable, Sendable {
    /// Read files only. Used by Check.
    case readOnly
    /// Create and change files, and run shell commands if allowed.
    case edit(canRunCommands: Bool)
}

extension AgentKind {
}

nonisolated struct AgentStatus: Equatable, Sendable {
    var executable: URL?
    var version: String?
    var signedIn: Bool?
    var detail: String?

    var isInstalled: Bool { executable != nil }
    var isReady: Bool { isInstalled && signedIn == true }
}

/// Finds agents on this Mac and checks whether they're signed in.
@Observable
final class AgentCenter {
    static let shared = AgentCenter()

    private(set) var statuses: [AgentKind: AgentStatus] = [:]
    private(set) var isChecking = false

    private init() {
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refreshAfterReturning() }
        }
    }

    /// Someone coming back to the app may have just finished an install or sign-in in Terminal.
    private func refreshAfterReturning() async {
        NSLog("[AMDEBUG] app became active; checked=%d checking=%d notReady=%@", !statuses.isEmpty, isChecking, statuses.filter { !$0.value.isReady }.map(\.key.rawValue).joined(separator: ","))
        guard !statuses.isEmpty, !isChecking, statuses.values.contains(where: { !$0.isReady }) else { return }
        await refresh()
    }

    func status(of kind: AgentKind) -> AgentStatus? {
        statuses[kind]
    }

    func refreshIfNeeded() async {
        guard statuses.isEmpty, !isChecking else { return }
        await refresh()
    }

    func refresh() async {
        NSLog("[AMDEBUG] AgentCenter.refresh started")
        isChecking = true
        defer { isChecking = false }
        let environment = await ShellEnvironment.shared.environment()
        await withTaskGroup(of: (AgentKind, AgentStatus).self) { group in
            for kind in AgentKind.allCases {
                group.addTask { (kind, await Self.check(kind, environment: environment)) }
            }
            for await (kind, status) in group {
                statuses[kind] = status
            }
        }
    }

    /// Discards the agent's current credentials, so the next sign-in starts fresh, then checks again.
    func disconnect(_ kind: AgentKind) async {
        guard let executable = statuses[kind]?.executable else { return }
        isChecking = true
        let environment = await ShellEnvironment.shared.environment()
        _ = try? await ProcessRunner.run(executable: executable, arguments: kind.signOutArguments, environment: environment)
        await refresh()
    }

    private nonisolated static func check(_ kind: AgentKind, environment: [String: String]) async -> AgentStatus {
        guard let executable = kind.locate(in: environment) else {
            return AgentStatus(detail: "Not installed")
        }
        var status = AgentStatus(executable: executable)

        if let result = try? await ProcessRunner.run(executable: executable, arguments: ["--version"], environment: environment) {
            status.version = result.stdout.split(whereSeparator: \.isNewline).first.map(String.init)
        }

        switch kind {
        case .claudeCode:
            let result = try? await ProcessRunner.run(
                executable: executable,
                arguments: ["auth", "status", "--json"],
                environment: environment
            )
            NSLog("[AMDEBUG] claude auth status: exe=%@ exit=%d stdout=%@ stderr=%@ envKeys=%@", executable.path, result?.exitCode ?? -999, result?.stdout ?? "<nil>", result?.stderr ?? "<nil>", environment.keys.filter { $0.contains("CLAUDE") || $0.contains("ANTHROPIC") }.sorted().joined(separator: ","))
            if let data = result?.stdout.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let loggedIn = json["loggedIn"] as? Bool {
                status.signedIn = loggedIn
                status.detail = loggedIn ? (json["authMethod"] as? String).map { "Signed in (\($0))" } : "Not signed in"
            } else {
                status.detail = "Couldn't read sign-in status"
            }
        case .codex:
            let result = try? await ProcessRunner.run(
                executable: executable,
                arguments: ["login", "status"],
                environment: environment
            )
            status.signedIn = result?.exitCode == 0
            let message = [result?.stdout, result?.stderr].compactMap { $0 }.joined(separator: "\n")
                .split(whereSeparator: \.isNewline).first.map(String.init)
            status.detail = status.signedIn == true ? (message ?? "Signed in") : "Not signed in"
        }
        return status
    }

    /// Opens Terminal and runs a command there, for installs and sign-ins that need the user.
    static func runInTerminal(_ command: String) {
        let script = FileManager.default.temporaryDirectory
            .appending(path: "anything-machine-\(UUID().uuidString.prefix(8)).command")
        let contents = "#!/bin/zsh -l\n\(command)\n"
        do {
            try contents.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            NSWorkspace.shared.open(script)
        } catch {
            NSSound.beep()
        }
    }
}
