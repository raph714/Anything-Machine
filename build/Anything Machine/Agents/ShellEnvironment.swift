import Foundation

/// Apps launched from Finder don't get the user's shell PATH, so agents like `claude` and `codex`
/// wouldn't be found. This loads the PATH from a login shell once and reuses it.
final class ShellEnvironment {
    static let shared = ShellEnvironment()

    private var cached: [String: String]?
    private var loading: Task<[String: String], Never>?

    func environment() async -> [String: String] {
        if let cached { return cached }
        if let loading { return await loading.value }
        let task = Task.detached { await Self.load() }
        loading = task
        let environment = await task.value
        cached = environment
        loading = nil
        return environment
    }

    nonisolated static func find(_ executable: String, in environment: [String: String]) -> URL? {
        let fm = FileManager.default
        for directory in (environment["PATH"] ?? "").split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(directory)).appending(path: executable)
            if fm.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    private nonisolated static func load() async -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let shell = environment["SHELL"] ?? "/bin/zsh"
        let marker = "__ANYTHING_MACHINE_PATH__"

        var directories: [String] = []
        if let result = try? await ProcessRunner.run(
            executable: URL(fileURLWithPath: shell),
            arguments: ["-ilc", "printf '\(marker)%s\(marker)' \"$PATH\""],
            environment: environment,
            timeout: .seconds(10)
        ) {
            let parts = result.stdout.components(separatedBy: marker)
            if parts.count >= 3 {
                directories += parts[1].split(separator: ":").map(String.init)
            }
        }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        directories += (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        directories += [
            "\(home)/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.bun/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.volta/bin",
            "\(home)/.cargo/bin",
            "/usr/bin", "/bin", "/usr/sbin", "/sbin",
        ]

        var seen = Set<String>()
        environment["PATH"] = directories.filter { seen.insert($0).inserted }.joined(separator: ":")
        return environment
    }
}
