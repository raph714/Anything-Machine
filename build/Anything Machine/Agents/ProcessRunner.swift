import Foundation

nonisolated enum OutputChannel: Sendable {
    case stdout
    case stderr
}

nonisolated final class ProcessHandle: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) {
        self.process = process
    }

    var isRunning: Bool { process.isRunning }

    /// Terminates the process and everything it started.
    func terminate() {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        for child in Self.descendants(of: pid).reversed() {
            kill(child, SIGTERM)
        }
        process.terminate()
    }

    private static func descendants(of pid: pid_t) -> [pid_t] {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-P", String(pid)]
        let pipe = Pipe()
        pgrep.standardOutput = pipe
        pgrep.standardError = FileHandle.nullDevice
        guard (try? pgrep.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        pgrep.waitUntilExit()
        let children = String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .compactMap { pid_t($0) }
        return children.flatMap { [$0] + descendants(of: $0) }
    }
}

nonisolated enum ProcessRunner {
    struct Result: Sendable {
        var exitCode: Int32
        var stdout: String
        var stderr: String
    }

    /// Starts a process and streams its output line by line. The returned task finishes with the exit code.
    static func start(
        executable: URL,
        arguments: [String],
        environment: [String: String]?,
        directory: URL?,
        input: Data? = nil,
        onLine: @escaping @Sendable (OutputChannel, String) -> Void
    ) throws -> (handle: ProcessHandle, exit: Task<Int32, Never>) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }
        if let directory { process.currentDirectoryURL = directory }

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        let stdin = input == nil ? nil : Pipe()
        process.standardInput = stdin ?? FileHandle.nullDevice

        let (exitCodes, continuation) = AsyncStream<Int32>.makeStream()
        process.terminationHandler = { finished in
            continuation.yield(finished.terminationStatus)
            continuation.finish()
        }

        // Start reading before the process runs, so a fast writer can never fill a pipe nobody is draining.
        let outReader = LineReader(handle: stdout.fileHandleForReading, channel: .stdout, onLine: onLine)
        let errReader = LineReader(handle: stderr.fileHandleForReading, channel: .stderr, onLine: onLine)
        outReader.start()
        errReader.start()

        do {
            try process.run()
        } catch {
            outReader.stop()
            errReader.stop()
            throw error
        }

        if let input, let stdin {
            Task.detached {
                try? stdin.fileHandleForWriting.write(contentsOf: input)
                try? stdin.fileHandleForWriting.close()
            }
        }

        let exit = Task.detached { () -> Int32 in
            var code: Int32 = -1
            for await value in exitCodes { code = value }
            // Background children can hold the pipes open; don't wait on them forever.
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await outReader.waitUntilFinished()
                    await errReader.waitUntilFinished()
                }
                group.addTask { try? await Task.sleep(for: .seconds(2)) }
                await group.next()
                group.cancelAll()
            }
            outReader.stop()
            errReader.stop()
            return code
        }

        return (ProcessHandle(process), exit)
    }

    /// Runs a process to completion and collects its output.
    static func run(
        executable: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        directory: URL? = nil,
        timeout: Duration = .seconds(30)
    ) async throws -> Result {
        let collector = LineCollector()
        let (handle, exit) = try start(
            executable: executable,
            arguments: arguments,
            environment: environment,
            directory: directory
        ) { channel, line in
            collector.append(line, to: channel)
        }

        let timer = Task.detached {
            try await Task.sleep(for: timeout)
            handle.terminate()
        }
        let code = await exit.value
        timer.cancel()
        return Result(exitCode: code, stdout: collector.text(.stdout), stderr: collector.text(.stderr))
    }
}

/// Reads a pipe as data arrives and hands over complete lines, however long they are.
/// `FileHandle.bytes.lines` stopped delivering after the pipe's first 64 KB, which left agents' output unread
/// and stalled them. A readability handler reads on its own dispatch queue and never blocks a concurrency thread.
nonisolated private final class LineReader: @unchecked Sendable {
    private let handle: FileHandle
    private let channel: OutputChannel
    private let onLine: @Sendable (OutputChannel, String) -> Void
    private let lock = NSLock()
    private var buffer = Data()
    private var isFinished = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(handle: FileHandle, channel: OutputChannel, onLine: @escaping @Sendable (OutputChannel, String) -> Void) {
        self.handle = handle
        self.channel = channel
        self.onLine = onLine
    }

    func start() {
        handle.readabilityHandler = { [self] handle in
            let data = handle.availableData
            if data.isEmpty {
                finish()
            } else {
                receive(data)
            }
        }
    }

    /// Stops reading, delivering whatever partial line is left.
    func stop() {
        finish()
    }

    func waitUntilFinished() async {
        await withCheckedContinuation { continuation in
            let alreadyFinished = lock.withLock {
                if isFinished { return true }
                waiters.append(continuation)
                return false
            }
            if alreadyFinished { continuation.resume() }
        }
    }

    private func receive(_ data: Data) {
        let lines: [String] = lock.withLock {
            buffer.append(data)
            var result: [String] = []
            var start = buffer.startIndex
            while let newline = buffer[start...].firstIndex(of: 0x0A) {
                result.append(String(decoding: buffer[start..<newline], as: UTF8.self))
                start = buffer.index(after: newline)
            }
            if start != buffer.startIndex {
                buffer = Data(buffer[start...])
            }
            return result
        }
        deliver(lines)
    }

    private func finish() {
        let (remaining, continuations): ([String], [CheckedContinuation<Void, Never>]) = lock.withLock {
            guard !isFinished else { return ([], []) }
            isFinished = true
            handle.readabilityHandler = nil
            let leftover = buffer.isEmpty ? [] : [String(decoding: buffer, as: UTF8.self)]
            buffer = Data()
            let pending = waiters
            waiters = []
            return (leftover, pending)
        }
        deliver(remaining)
        continuations.forEach { $0.resume() }
    }

    private func deliver(_ lines: [String]) {
        for line in lines {
            let trimmed = line.hasSuffix("\r") ? String(line.dropLast()) : line
            if !trimmed.isEmpty {
                onLine(channel, trimmed)
            }
        }
    }
}

nonisolated private final class LineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stdout: [String] = []
    private var stderr: [String] = []

    func append(_ line: String, to channel: OutputChannel) {
        lock.withLock {
            switch channel {
            case .stdout: stdout.append(line)
            case .stderr: stderr.append(line)
            }
        }
    }

    func text(_ channel: OutputChannel) -> String {
        lock.withLock {
            (channel == .stdout ? stdout : stderr).joined(separator: "\n")
        }
    }
}
