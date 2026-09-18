import Foundation
import Observation
import os

extension Logger {
    static let anythingMachine = Logger(subsystem: "raphaeldefranco.Anything-Machine", category: "build")
}

enum BuildPhase: Equatable {
    case idle
    case checking(AgentKind)
    case building(AgentKind)
    case verifying(AgentKind)
    case importing(AgentKind)
    case expanding(AgentKind)
    case running
}

/// What the current or last agent operation has done, shown above the log so its cost is never a surprise.
struct RunStats: Equatable {
    var startedAt: Date
    var finishedAt: Date?
    var toolCalls = 0
    /// New input tokens, including input written to the prompt cache.
    var inputTokens = 0
    /// Input tokens read back from the prompt cache. Each step of a run re-reads the conversation so far.
    var cachedInputTokens = 0
    var outputTokens = 0

    func summary(now: Date) -> String {
        var parts = ["\(toolCalls) tool \(toolCalls == 1 ? "call" : "calls")"]
        let totalInput = inputTokens + cachedInputTokens
        if totalInput > 0 {
            parts.append("\(Self.compact(totalInput)) tokens in (\(Self.compact(cachedInputTokens)) cached)")
        }
        if outputTokens > 0 {
            parts.append("\(Self.compact(outputTokens)) out")
        }
        parts.append(Self.duration((finishedAt ?? now).timeIntervalSince(startedAt)))
        return parts.joined(separator: " · ")
    }

    static func compact(_ count: Int) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000) }
        if count >= 1_000 { return "\(count / 1_000)K" }
        return "\(count)"
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = max(Int(seconds), 0)
        return total >= 60 ? "\(total / 60)m \(total % 60)s" : "\(total)s"
    }
}

/// Checks, builds and verifies a project by handing its lines to a local coding agent, and runs the result.
@Observable
final class BuildSystem {
    private(set) var phase: BuildPhase = .idle
    private(set) var log: [LogEntry] = []
    private(set) var statusMessage = "Ready"
    private(set) var runStats: RunStats?

    @ObservationIgnored private weak var project: Project?
    @ObservationIgnored private var handle: ProcessHandle?
    @ObservationIgnored private var stopRequested = false

    private static let maxLogEntries = 5000

    init(project: Project) {
        self.project = project
    }

    var isBusy: Bool { phase != .idle }

    /// Builds every line that changed, or just the given lines.
    func build(_ lines: [InstructionLine]? = nil) {
        Task { await performBuild(explicitTargets: lines) }
    }

    /// Builds anything that changed, then runs the product if every built line was verified.
    func buildAndRun() {
        Task {
            guard await performBuild() else {
                if phase == .idle && !stopRequested {
                    append(.warning, "Not running, because the build didn't fully succeed.")
                }
                return
            }
            await performRun()
        }
    }

    func run() {
        Task { await performRun() }
    }

    /// Reviews unimplemented lines for problems without writing any code.
    func check() {
        Task { await performCheck() }
    }

    /// Verifies exactly the given lines. Otherwise verifies implemented lines that were never verified or whose code
    /// changed since, or every implemented line when `all` is true.
    func verify(_ lines: [InstructionLine]? = nil, all: Bool = false) {
        Task {
            guard let project, phase == .idle else { return }
            project.save()
            let targets = lines
                ?? (all ? project.activeLines.filter { $0.node.status == .implemented } : project.linesNeedingVerification)
            log.removeAll()
            guard !targets.isEmpty else {
                append(.success, all
                    ? "There are no implemented lines to verify."
                    : "Every implemented line is verified, and none of their code changed since. Choose Verify All Again to recheck them.")
                statusMessage = "Nothing to verify"
                return
            }
            runStats = RunStats(startedAt: Date())
            await performVerify(targets, afterBuild: false)
        }
    }

    /// Has the agent write instructions describing the project's imported product folder.
    func importExisting() {
        Task { await performImport() }
    }

    /// Asks the agent to break a line down into child sub-processes and adds them to the tree.
    func expandWithAI(_ line: InstructionLine) {
        Task { await performExpand(line) }
    }

    func stop() {
        stopRequested = true
        handle?.terminate()
    }

    func clearLog() {
        log.removeAll()
    }

    // MARK: Build

    /// Returns true when every built line passed verification, with no issues left.
    @discardableResult
    private func performBuild(explicitTargets: [InstructionLine]? = nil) async -> Bool {
        guard let project, phase == .idle else { return false }
        project.save()

        let fm = FileManager.default
        let agent = project.state.agent
        // An empty or missing build folder means a clean build: every line gets built again.
        let buildIsEmpty = ((try? fm.contentsOfDirectory(atPath: project.buildURL.path)) ?? []).isEmpty
        let activeLines = project.activeLines
        // Building one line on its own leaves the rest alone, removed lines included.
        var targets = explicitTargets?.filter { !$0.node.text.isEmpty }
            ?? activeLines.filter { buildIsEmpty || $0.node.status != .implemented }
        let removed = explicitTargets == nil && !buildIsEmpty ? project.removedLines : []
        // Targets rewritten since their code was built. Their old code is deleted before the new text is built.
        let replaced: [RemovedLine] = buildIsEmpty ? [] : targets.compactMap { target in
            guard let entry = project.map.entry(for: target.node.lineID, in: target.file.relativePath),
                  entry.builtText != target.node.text, !entry.code.isEmpty
            else { return nil }
            return RemovedLine(instructionPath: target.file.relativePath, lineID: target.node.lineID, entry: entry)
        }
        let launcherMissing = !fm.fileExists(atPath: project.runScriptURL.path)

        log.removeAll()
        guard !targets.isEmpty || !removed.isEmpty || (launcherMissing && !activeLines.isEmpty) else {
            append(.success, activeLines.isEmpty ? "There are no instructions to build yet." : "Everything is up to date.")
            statusMessage = activeLines.isEmpty ? "Nothing to build" : "Up to date"
            return !activeLines.isEmpty && project.nodesWithIssues.isEmpty
        }

        if buildIsEmpty && activeLines.contains(where: { $0.node.status == .implemented }) {
            append(.info, "The build folder is empty, so every line will be built again.")
        }

        phase = .building(agent)
        stopRequested = false
        runStats = RunStats(startedAt: Date())

        for target in targets {
            target.node.status = .inProgress
            if !target.node.isBug {
                target.node.issue = nil
            }
            target.node.verification = nil
        }

        let stamp = Self.timestamp()
        try? fm.createDirectory(at: project.buildURL, withIntermediateDirectories: true)
        try? fm.createDirectory(at: project.metadataURL, withIntermediateDirectories: true)

        // Old code is deleted in a run of its own. The run that builds starts fresh, so it has never seen that code.
        var deletion = DeletionOutcome()
        if !removed.isEmpty || !replaced.isEmpty {
            guard let outcome = await performDeletion(removed: removed, replaced: replaced, stamp: stamp, project: project) else {
                revert(targets)
                finishPhase()
                return false
            }
            deletion = outcome
            // A line whose old code may still be in the product isn't built until that code is gone.
            targets.removeAll { deletion.unaccounted.contains($0.node.lineID) }
        }

        guard !targets.isEmpty || launcherMissing else {
            statusMessage = deletion.succeeded ? "Build finished: old code deleted" : "Build finished with problems"
            append(deletion.succeeded ? .success : .warning, statusMessage)
            finishPhase()
            return deletion.succeeded
        }

        statusMessage = "Building with \(agent.displayName)…"
        append(.info, targets.isEmpty
            ? "Writing the launcher with \(agent.displayName)"
            : "Building \(targets.count) changed \(targets.count == 1 ? "line" : "lines") with \(agent.displayName)")
        try? fm.removeItem(at: project.reportURL)

        let run = await runAgent(
            prompt: BuildPrompt.make(project: project, targets: targets, focused: explicitTargets != nil),
            logName: "build-\(stamp)",
            workingDirectory: project.buildURL,
            additionalDirectories: [project.metadataURL],
            access: .edit(canRunCommands: project.state.agentCanRunCommands),
            sharedContext: AnythingMachinePrompt.shared(project),
            deniedTools: oldCodeSources(project)
        )

        guard let run, !stopRequested else {
            revert(targets)
            append(.warning, stopRequested ? "Build stopped." : "The build didn't run.")
            statusMessage = stopRequested ? "Build stopped" : "Build failed"
            finishPhase()
            return false
        }

        guard let report = AgentReport.read(from: project.reportURL) else {
            revert(targets)
            if targets.isEmpty && fm.fileExists(atPath: project.runScriptURL.path) {
                append(.success, "Wrote the launcher.")
                statusMessage = "Build succeeded"
                finishPhase()
                return deletion.succeeded
            }
            append(.error, run.exitCode == 0
                ? "\(agent.displayName) finished without writing its build report, so no lines were marked implemented."
                : "\(agent.displayName) exited with code \(run.exitCode).")
            statusMessage = "Build failed"
            finishPhase()
            return false
        }
        try? fm.moveItem(at: project.reportURL, to: project.logsURL.appending(path: "build-\(stamp)-report.json"))

        let outcome = applyBuildReport(report, targets: targets, deletion: deletion, project: project)
        finishPhase()

        return outcome.succeeded
    }

    /// What the deletion run left for the build to know about.
    private struct DeletionOutcome {
        /// Rewritten lines whose old code the deletion run didn't account for.
        var unaccounted: Set<String> = []
        var removedCount = 0
        /// Removed lines whose code the deletion run didn't account for. The map keeps them, so the next build tries again.
        var unconfirmedRemovals = 0

        var succeeded: Bool { unaccounted.isEmpty && unconfirmedRemovals == 0 }
    }

    /// Places copies of old code live outside the product: version history, earlier runs' prompts and output, and
    /// Claude Code's saved sessions. The build run is denied all of them, so it builds a rewritten line from its text alone.
    private func oldCodeSources(_ project: Project) -> [String] {
        let sessions = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/projects").path
        return [
            "Bash(git:*)",
            "Read(/\(project.logsURL.path)/**)",
            "Bash(*.anything/logs*)",
            "Read(/\(sessions)/**)",
            "Bash(*.claude/projects*)",
        ]
    }

    /// Has the agent delete the code of removed and rewritten lines. This run is the only one that reads that code.
    /// Its map entries are cleared once the code is gone, so the build run can't find the old text or code there either.
    /// Returns nil when the run didn't finish.
    private func performDeletion(removed: [RemovedLine], replaced: [RemovedLine], stamp: String, project: Project) async -> DeletionOutcome? {
        let fm = FileManager.default
        let agent = project.state.agent
        statusMessage = "Deleting old code with \(agent.displayName)…"
        var scope: [String] = []
        if !replaced.isEmpty { scope.append("\(replaced.count) rewritten \(replaced.count == 1 ? "line" : "lines")") }
        if !removed.isEmpty { scope.append("\(removed.count) removed \(removed.count == 1 ? "line" : "lines")") }
        append(.info, "Deleting the old code for \(scope.joined(separator: " and ")) with \(agent.displayName)")
        try? fm.removeItem(at: project.reportURL)

        let run = await runAgent(
            prompt: DeletePrompt.make(project: project, removed: removed, replaced: replaced),
            logName: "delete-\(stamp)",
            workingDirectory: project.buildURL,
            additionalDirectories: [project.metadataURL],
            access: .edit(canRunCommands: project.state.agentCanRunCommands),
            sharedContext: AnythingMachinePrompt.shared(project)
        )

        guard let run, !stopRequested else {
            append(.warning, stopRequested ? "Build stopped." : "The run that deletes old code didn't start.")
            statusMessage = stopRequested ? "Build stopped" : "Build failed"
            return nil
        }
        guard let report = AgentReport.read(from: project.reportURL) else {
            append(.error, run.exitCode == 0
                ? "\(agent.displayName) finished without saying what it deleted, so nothing was built."
                : "\(agent.displayName) exited with code \(run.exitCode) while deleting old code, so nothing was built.")
            statusMessage = "Build failed"
            return nil
        }
        try? fm.moveItem(at: project.reportURL, to: project.logsURL.appending(path: "delete-\(stamp)-report.json"))
        if let summary = report.summary, !summary.isEmpty {
            append(.agent, summary)
        }

        var outcome = DeletionOutcome()
        var mapChanges: [(instructionPath: String, lineID: String, entry: MapEntry?)] = []
        for old in removed + replaced {
            let isRemoved = removed.contains { $0.id == old.id }
            let outcomes = report.nodes.first { $0.id == old.lineID }?.oldCode ?? []
            for kept in outcomes where kept.result == "kept" {
                append(.info, "Kept old code for “\(old.entry.builtText)”: \(kept.file)\(kept.symbol.map { " › \($0)" } ?? "") — \(kept.reason ?? "no reason given")")
            }
            let left = old.entry.code.filter { location in !outcomes.contains { $0.covers(location) } }
            guard left.isEmpty else {
                let places = left.map(\.summary).joined(separator: "; ")
                if isRemoved {
                    outcome.unconfirmedRemovals += 1
                    append(.warning, "The agent didn't say what happened to the code for removed line “\(old.entry.builtText)”: \(places). The next build tries again.")
                } else {
                    outcome.unaccounted.insert(old.lineID)
                    append(.warning, "The agent didn't say whether it deleted the old code for “\(old.entry.builtText)”, so the line wasn't built: \(places)")
                    if let line = project.locate(lineID: old.lineID) {
                        line.node.status = .unimplemented
                        if !line.node.isBug {
                            line.node.issue = "The old code for this line may still be in the product, so it wasn't built. The next build tries to delete it again: \(places)"
                        }
                    }
                }
                continue
            }
            // The code is gone, so the map forgets the old text and where it was.
            mapChanges.append((old.instructionPath, old.lineID, nil))
            if isRemoved { outcome.removedCount += 1 }
        }
        project.map.update(mapChanges, buildURL: project.buildURL)
        return outcome
    }

    private func applyBuildReport(_ report: AgentReport, targets: [InstructionLine], deletion: DeletionOutcome, project: Project) -> (built: [InstructionLine], succeeded: Bool) {
        var built: [InstructionLine] = []
        var issues = 0
        var mapChanges: [(instructionPath: String, lineID: String, entry: MapEntry?)] = []

        for entry in report.nodes {
            switch entry.result {
            case "implemented":
                guard let line = project.locate(lineID: entry.id) else { continue }
                let existing = project.map.entry(for: line.node.lineID, in: line.file.relativePath)
                let code = entry.locations ?? existing?.code ?? []
                mapChanges.append((line.file.relativePath, line.node.lineID, MapEntry(builtText: line.node.text, code: code)))
                if line.node.status == .inProgress && !built.contains(where: { $0.node === line.node }) {
                    line.node.status = .implemented
                    built.append(line)
                }
            default:
                guard let line = project.locate(lineID: entry.id) else { continue }
                if line.node.status == .inProgress { issues += 1 }
                line.node.status = .unimplemented
                line.node.issue = entry.issue ?? "The agent couldn't implement this line."
                line.node.isBug = false
            }
        }
        project.map.update(mapChanges, buildURL: project.buildURL)

        let missing = targets.filter { target in
            target.node.status == .inProgress && !built.contains(where: { $0.node === target.node })
        }
        revert(missing)

        if let summary = report.summary, !summary.isEmpty {
            append(.agent, summary)
        }
        if !missing.isEmpty {
            append(.warning, "The agent didn't report on \(missing.count) \(missing.count == 1 ? "line" : "lines"). They stay unimplemented.")
        }
        for (file, node) in project.nodesWithIssues where targets.contains(where: { $0.node === node }) {
            append(.warning, "\(file.name): \(node.text) — \(node.issue ?? "")")
        }

        var parts = ["\(built.count) built"]
        if deletion.removedCount > 0 { parts.append("\(deletion.removedCount) removed") }
        if issues > 0 { parts.append("\(issues) \(issues == 1 ? "issue" : "issues")") }
        if !deletion.unaccounted.isEmpty { parts.append("\(deletion.unaccounted.count) not built because old code may remain") }
        if deletion.unconfirmedRemovals > 0 { parts.append("\(deletion.unconfirmedRemovals) removals unconfirmed") }
        if !missing.isEmpty { parts.append("\(missing.count) not built") }
        let succeeded = issues == 0 && missing.isEmpty && deletion.succeeded
        statusMessage = "Build \(succeeded ? "finished" : "finished with problems"): \(parts.joined(separator: ", "))"
        append(succeeded ? .success : .warning, statusMessage)
        return (built, succeeded)
    }

    private func revert(_ targets: [InstructionLine]) {
        for target in targets where target.node.status == .inProgress {
            target.node.status = .unimplemented
        }
    }

    // MARK: Verify

    private struct VerifyTally {
        var passed = 0
        var failed = 0
        var unreported = 0
    }

    /// Verifies lines in batches, one agent run each, saving results after every run so stopping keeps what's done.
    /// Right after a build, the agent uses the product; otherwise it reviews the code, which costs far less.
    /// Returns true when every line passed.
    @discardableResult
    private func performVerify(_ lines: [InstructionLine], afterBuild: Bool) async -> Bool {
        guard let project, phase == .idle else { return false }
        guard !lines.isEmpty else { return true }

        let agent = project.state.agent
        let depth: VerificationDepth = afterBuild ? .exercise : .review
        let batches = VerifyPrompt.batches(for: lines)
        phase = .verifying(agent)
        stopRequested = false
        let method = depth == .review ? "by reviewing the code" : "by using the product"
        append(.info, "Verifying \(lines.count) \(lines.count == 1 ? "line" : "lines") \(method), in \(batches.count) \(batches.count == 1 ? "run" : "runs") of up to \(VerifyPrompt.batchSize) lines")

        var tally = VerifyTally()
        var finishedBatches = 0
        var lastBatchFailed = false
        for (index, batch) in batches.enumerated() {
            statusMessage = batches.count == 1
                ? "Verifying with \(agent.displayName)…"
                : "Verifying \(index + 1) of \(batches.count) with \(agent.displayName)…"
            if batches.count > 1 {
                append(.info, "Run \(index + 1) of \(batches.count): \(batch.count) lines from \(batch[0].file.relativePath)")
            }
            guard await verifyBatch(batch, depth: depth, afterBuild: afterBuild, project: project, tally: &tally) else {
                lastBatchFailed = true
                break
            }
            finishedBatches += 1
            if stopRequested { break }
        }

        // A failed run already reported its own lines, so only count the runs that never started.
        let skipped = batches.dropFirst(finishedBatches + (lastBatchFailed ? 1 : 0)).reduce(0) { $0 + $1.count }
        if skipped > 0 {
            append(.warning, "\(skipped) \(skipped == 1 ? "line wasn't" : "lines weren't") verified. Choose Verify to continue where this left off.")
        }

        var parts = ["\(tally.passed) passed"]
        if tally.failed > 0 { parts.append("\(tally.failed) failed") }
        let succeeded = finishedBatches == batches.count && tally.failed == 0 && tally.unreported == 0
        statusMessage = finishedBatches == 0 ? "Not verified" : "Verified: \(parts.joined(separator: ", "))"
        append(succeeded ? .success : .warning, statusMessage)
        finishPhase()
        return succeeded
    }

    /// Runs one verification batch and applies its report. Returns false when the run produced no report.
    private func verifyBatch(_ lines: [InstructionLine], depth: VerificationDepth, afterBuild: Bool, project: Project, tally: inout VerifyTally) async -> Bool {
        let fm = FileManager.default
        let previous = lines.map { (node: $0.node, status: $0.node.status) }
        for line in lines { line.node.status = .inProgress }

        let stamp = Self.timestamp()
        try? fm.createDirectory(at: project.verifyScratchURL, withIntermediateDirectories: true)
        try? fm.removeItem(at: project.verifyReportURL)

        let run = await runAgent(
            prompt: VerifyPrompt.make(project: project, lines: lines, depth: depth),
            logName: "verify-\(stamp)",
            workingDirectory: project.buildURL,
            additionalDirectories: [project.metadataURL],
            access: .edit(canRunCommands: project.state.agentCanRunCommands),
            effort: depth == .review ? .low : .standard,
            sharedContext: AnythingMachinePrompt.shared(project)
        )

        let report = AgentReport.read(from: project.verifyReportURL)
        guard run != nil, !stopRequested, let report else {
            // Nothing was proven either way. Built lines count as implemented but unverified.
            for (node, status) in previous where node.status == .inProgress {
                node.status = afterBuild ? .implemented : status
            }
            append(.warning, stopRequested
                ? "Verification stopped. These lines stay unverified."
                : "Verification didn't produce a report, so these lines stay unverified.")
            project.save()
            return false
        }
        try? fm.moveItem(at: project.verifyReportURL, to: project.logsURL.appending(path: "verify-\(stamp)-report.json"))

        var mapChanges: [(instructionPath: String, lineID: String, entry: MapEntry?)] = []
        let now = Date()
        for entry in report.nodes {
            guard let line = lines.first(where: { $0.node.lineID == entry.id }) else { continue }
            let node = line.node
            let evidence = entry.evidence ?? ""
            switch entry.result {
            case "passed":
                node.status = .implemented
                node.issue = nil
                node.isBug = false
                node.verification = Verification(result: .passed, evidence: evidence, date: now)
                let existing = project.map.entry(for: node.lineID, in: line.file.relativePath)
                mapChanges.append((line.file.relativePath, node.lineID, MapEntry(builtText: node.text, code: entry.locations ?? existing?.code ?? [])))
                tally.passed += 1
            default:
                node.status = .unimplemented
                node.issue = evidence.isEmpty ? "Verification failed." : "Verification failed: \(evidence)"
                node.verification = Verification(result: .failed, evidence: evidence, date: now)
                tally.failed += 1
            }
        }
        project.map.update(mapChanges, buildURL: project.buildURL)

        var unreported = 0
        for (node, status) in previous where node.status == .inProgress {
            node.status = afterBuild ? .implemented : status
            unreported += 1
        }
        if unreported > 0 {
            append(.warning, "Verification didn't report on \(unreported) \(unreported == 1 ? "line" : "lines"). They stay unverified.")
        }
        tally.unreported += unreported
        project.save()
        return true
    }

    // MARK: Check

    private func performCheck() async {
        guard let project, phase == .idle else { return }
        project.save()

        let targets = project.activeLines.filter { $0.node.status != .implemented }
        log.removeAll()
        guard !targets.isEmpty else {
            append(.success, "Every line is implemented, so there's nothing to check.")
            statusMessage = "Nothing to check"
            return
        }

        let agent = project.state.agent
        phase = .checking(agent)
        stopRequested = false
        runStats = RunStats(startedAt: Date())
        statusMessage = "Checking with \(agent.displayName)…"
        append(.info, "Checking \(targets.count) \(targets.count == 1 ? "line" : "lines") with \(agent.displayName), without changing any files")

        let workingDirectory = FileManager.default.fileExists(atPath: project.buildURL.path) ? project.buildURL : project.rootURL
        let run = await runAgent(
            prompt: CheckPrompt.make(project: project, targets: targets),
            logName: "check-\(Self.timestamp())",
            workingDirectory: workingDirectory,
            additionalDirectories: [],
            access: .readOnly,
            effort: .low,
            sharedContext: AnythingMachinePrompt.shared(project)
        )
        goIdle()

        guard !stopRequested else {
            append(.warning, "Check stopped.")
            statusMessage = "Check stopped"
            return
        }
        guard let message = run?.finalMessage, let report = AgentReport.parse(message: message) else {
            append(.error, "The check didn't return a report, so no issues changed.")
            statusMessage = "Check failed"
            return
        }

        var issues = 0
        var ready = 0
        for entry in report.nodes {
            guard let line = targets.first(where: { $0.node.lineID == entry.id }) else { continue }
            if entry.result == "issue", let issue = entry.issue, !issue.isEmpty {
                line.node.issue = issue
                issues += 1
            } else {
                line.node.issue = nil
                ready += 1
            }
        }
        project.save()

        statusMessage = issues == 0
            ? "Check passed: \(ready) \(ready == 1 ? "line" : "lines") ready to build"
            : "Check found \(issues) \(issues == 1 ? "issue" : "issues")"
        append(issues == 0 ? .success : .warning, statusMessage)
    }

    // MARK: Import

    private func performImport() async {
        guard let project else { return }
        guard phase == .idle, project.state.needsImport else {
            Logger.anythingMachine.info("Import skipped: phase \(String(describing: self.phase), privacy: .public), needsImport \(project.state.needsImport)")
            return
        }
        let agent = project.state.agent

        log.removeAll()
        phase = .importing(agent)
        stopRequested = false
        runStats = RunStats(startedAt: Date())
        statusMessage = "Importing with \(agent.displayName)…"
        append(.info, "\(agent.displayName) is writing instructions describing \(project.state.buildFolder == "." ? "the project folder" : "“\(project.state.buildFolder)”")")

        // The agent works in the project folder, where the instructions go, and reads the product from wherever it is.
        let run = await runAgent(
            prompt: ImportPrompt.make(project: project),
            logName: "import-\(Self.timestamp())",
            workingDirectory: project.rootURL,
            additionalDirectories: project.buildIsInsideProjectFolder ? [] : [project.buildURL],
            access: .edit(canRunCommands: project.state.agentCanRunCommands),
            // A helper agent skims the product in small pieces, and an import needs all of it.
            allowsHelpers: false
        )
        goIdle()

        if stopRequested {
            append(.warning, "Import stopped. Choose Product > Import Existing Files to try again.")
            statusMessage = "Import stopped"
            return
        }

        project.reload()
        let lineCount = project.files.reduce(0) { $0 + $1.activeNodes.count }
        Logger.anythingMachine.info("Import finished: exit \(run?.exitCode ?? -1), \(project.files.count) files, \(lineCount) lines")
        guard let run, run.exitCode == 0, lineCount > 0 else {
            let reason = run.map { $0.exitCode == 0
                ? "\(agent.displayName) finished without writing any instructions."
                : "\(agent.displayName) exited with code \($0.exitCode)." } ?? "The import didn't run."
            append(.error, "\(reason) Choose Product > Import Existing Files to try again.")
            statusMessage = "Import failed"
            return
        }

        project.finishImport()
        statusMessage = "Imported \(lineCount) lines in \(project.files.count) \(project.files.count == 1 ? "file" : "files")"
        append(.success, statusMessage)
        append(.info, "Choose Product > Verify to prove the imported lines and map them to their code.")
    }

    // MARK: Expand

    private func performExpand(_ line: InstructionLine) async {
        guard let project, phase == .idle else { return }
        project.save()

        let agent = project.state.agent
        phase = .expanding(agent)
        stopRequested = false
        runStats = RunStats(startedAt: Date())
        statusMessage = "Expanding with \(agent.displayName)…"
        append(.info, "Expanding “\(line.node.text)” with \(agent.displayName)")

        let workingDirectory = FileManager.default.fileExists(atPath: project.buildURL.path) ? project.buildURL : project.rootURL
        let run = await runAgent(
            prompt: ExpandPrompt.make(project: project, target: line),
            logName: "expand-\(Self.timestamp())",
            workingDirectory: workingDirectory,
            additionalDirectories: [],
            access: .readOnly,
            effort: .low,
            sharedContext: AnythingMachinePrompt.shared(project)
        )
        goIdle()

        guard !stopRequested else {
            append(.warning, "Expand stopped.")
            statusMessage = "Expand stopped"
            return
        }
        guard let message = run?.finalMessage, let report = ExpandReport.parse(message: message) else {
            append(.error, "Expand didn't return a report, so no children were added.")
            statusMessage = "Expand failed"
            return
        }

        let before = line.file.undoSnapshot(focusedLineID: line.node.lineID, includesStatus: false)
        for text in report.children {
            line.node.addChild(AMNode(text: text))
        }
        line.node.isExpanded = true
        project.didEdit()
        if before.records != line.file.currentState().lines {
            project.registerUndo(restoring: before, in: line.file, actionName: "Expand with AI")
        }

        let count = report.children.count
        statusMessage = "Added \(count) sub-\(count == 1 ? "process" : "processes")"
        append(.success, statusMessage)
    }

    // MARK: Run

    private func performRun() async {
        guard let project, phase == .idle else { return }
        let script = project.runScriptURL
        guard FileManager.default.fileExists(atPath: script.path) else {
            append(.error, "Nothing to run yet. Build the project first.")
            return
        }

        phase = .running
        stopRequested = false
        statusMessage = "Running…"
        append(.info, "Running the product")

        let environment = await ShellEnvironment.shared.environment()
        do {
            let code = try await stream(
                executable: URL(fileURLWithPath: "/bin/zsh"),
                arguments: [script.path],
                environment: environment,
                directory: project.buildURL,
                input: nil
            ) { _, line in
                self.append(.output, line)
            }
            if stopRequested {
                append(.warning, "Stopped.")
                statusMessage = "Stopped"
            } else {
                append(code == 0 ? .success : .error, "Finished with exit code \(code).")
                statusMessage = code == 0 ? "Finished running" : "Run failed (exit \(code))"
            }
        } catch {
            append(.error, "Couldn't run the product: \(error.localizedDescription)")
            statusMessage = "Run failed"
        }
        goIdle()
    }

    // MARK: Helpers

    private struct AgentRun {
        let exitCode: Int32
        /// The agent's final reply, used by Check.
        let finalMessage: String?
    }

    /// Runs the project's agent with a prompt. Its output streams into the log and, line by line, into
    /// `.anything/logs`, and its tool calls and token usage add up in `runStats`.
    /// Returns nil when the agent isn't installed or couldn't start; the reason is already in the log.
    private func runAgent(
        prompt: String,
        logName: String,
        workingDirectory: URL,
        additionalDirectories: [URL],
        access: AgentAccess,
        effort: AgentEffort = .standard,
        allowsHelpers: Bool = true,
        sharedContext: String? = nil,
        deniedTools: [String] = []
    ) async -> AgentRun? {
        guard let project else { return nil }
        let agent = project.state.agent
        let environment = await ShellEnvironment.shared.environment()
        guard let executable = agent.locate(in: environment) else {
            append(.error, "\(agent.displayName) isn't installed. Open Agent Settings to install it.")
            return nil
        }

        let fm = FileManager.default
        try? fm.createDirectory(at: project.logsURL, withIntermediateDirectories: true)
        try? prompt.write(to: project.logsURL.appending(path: "\(logName)-prompt.md"), atomically: true, encoding: .utf8)
        // Claude Code gets the shared context as its system prompt, where its prompt cache carries it from one run to the next.
        var systemPromptFile: URL?
        if let sharedContext, agent == .claudeCode {
            let url = project.logsURL.appending(path: "\(logName)-system.md")
            if (try? sharedContext.write(to: url, atomically: true, encoding: .utf8)) != nil { systemPromptFile = url }
        }
        // Codex has no system prompt option, and a failed write leaves none, so the shared context leads the prompt instead.
        let input = systemPromptFile == nil ? [sharedContext, prompt].compactMap { $0 }.joined(separator: "\n\n") : prompt
        let outputURL = project.logsURL.appending(path: "\(logName)-output.jsonl")
        fm.createFile(atPath: outputURL.path, contents: nil)
        let outputFile = try? FileHandle(forWritingTo: outputURL)
        defer { try? outputFile?.close() }

        if runStats == nil { runStats = RunStats(startedAt: Date()) }
        runStats?.finishedAt = nil
        // Totals from earlier runs in this operation, so a run's closing report can replace only its own numbers.
        let baseline = (
            input: runStats?.inputTokens ?? 0,
            cached: runStats?.cachedInputTokens ?? 0,
            output: runStats?.outputTokens ?? 0
        )
        let parser = AgentOutputParser(kind: agent)
        var usageByMessage: [String: AgentUsage] = [:]
        var finalMessage: String?
        // Steps and conversation size are counted separately for the main agent (key "") and each helper agent it starts.
        var steps: [String: Int] = [:]
        var lastContext: [String: Int] = [:]
        let arguments = agent.arguments(workingDirectory: workingDirectory, additionalDirectories: additionalDirectories, access: access, effort: effort, allowsHelpers: allowsHelpers, systemPromptFile: systemPromptFile, deniedTools: deniedTools)
        Logger.anythingMachine.info("Starting \(agent.displayName, privacy: .public) for \(logName, privacy: .public): \(arguments.joined(separator: " "), privacy: .public)")

        do {
            let exitCode = try await stream(
                executable: executable,
                arguments: arguments,
                environment: environment,
                directory: workingDirectory,
                input: Data(input.utf8)
            ) { channel, line in
                try? outputFile?.write(contentsOf: Data((line + "\n").utf8))
                if let message = parser.finalMessage(for: line) {
                    finalMessage = message
                }
                if let usage = parser.usage(for: line) {
                    // One line per step, so a run that's going in circles shows itself.
                    if !usage.isRunTotal, let id = usage.messageID, usageByMessage[id] == nil {
                        let key = usage.helperID ?? ""
                        let context = usage.inputTokens + usage.cachedInputTokens
                        let growth = context - lastContext[key, default: 0]
                        lastContext[key] = context
                        steps[key, default: 0] += 1
                        let step = steps[key, default: 0]
                        let elapsed = RunStats.duration(Date().timeIntervalSince(runStats?.startedAt ?? Date()))
                        let label = usage.helperID == nil ? "Step" : "Helper step"
                        self.append(.info, "\(label) \(step) · conversation \(RunStats.compact(context)) tokens (\(growth >= 0 ? "+" : "")\(RunStats.compact(growth))) · \(elapsed)", fromHelper: usage.helperID != nil)
                    }
                    if usage.isRunTotal {
                        runStats?.inputTokens = baseline.input + usage.inputTokens
                        runStats?.cachedInputTokens = baseline.cached + usage.cachedInputTokens
                        runStats?.outputTokens = baseline.output + usage.outputTokens
                    } else {
                        let earlier = usage.messageID.flatMap { usageByMessage[$0] }
                        if let id = usage.messageID { usageByMessage[id] = usage }
                        runStats?.inputTokens += usage.inputTokens - (earlier?.inputTokens ?? 0)
                        runStats?.cachedInputTokens += usage.cachedInputTokens - (earlier?.cachedInputTokens ?? 0)
                        runStats?.outputTokens += usage.outputTokens - (earlier?.outputTokens ?? 0)
                    }
                }
                let fromHelper = parser.helperID(for: line) != nil
                for (kind, text) in parser.entries(for: line, channel: channel) {
                    if kind == .tool { runStats?.toolCalls += 1 }
                    self.append(kind, text, fromHelper: fromHelper)
                }
            }
            runStats?.finishedAt = Date()
            if let stats = runStats {
                append(.info, "So far: \(stats.summary(now: Date()))")
            }
            return AgentRun(exitCode: exitCode, finalMessage: finalMessage)
        } catch {
            runStats?.finishedAt = Date()
            append(.error, "Couldn't start \(agent.displayName): \(error.localizedDescription)")
            return nil
        }
    }

    private func finishPhase() {
        project?.save()
        // Read first, then write: assigning to an observed property while the same statement reads it
        // is two overlapping accesses, which Swift stops at runtime.
        if var stats = runStats, stats.finishedAt == nil {
            stats.finishedAt = Date()
            runStats = stats
        }
        goIdle()
    }

    /// Ends the current phase and picks up any instruction files that changed on disk while it ran.
    private func goIdle() {
        phase = .idle
        project?.reloadFilesChangedWhileBusy()
    }

    /// Runs a process, delivering its output lines on the main actor in order.
    private func stream(
        executable: URL,
        arguments: [String],
        environment: [String: String],
        directory: URL,
        input: Data?,
        onLine: (OutputChannel, String) -> Void
    ) async throws -> Int32 {
        let (lines, sink) = AsyncStream<(OutputChannel, String)>.makeStream()
        let (handle, exit) = try ProcessRunner.start(
            executable: executable,
            arguments: arguments,
            environment: environment,
            directory: directory,
            input: input
        ) { channel, line in
            sink.yield((channel, line))
        }
        self.handle = handle

        Task.detached {
            _ = await exit.value
            sink.finish()
        }
        for await (channel, line) in lines {
            onLine(channel, line)
        }
        self.handle = nil
        return await exit.value
    }

    private func append(_ kind: LogEntry.Kind, _ text: String, fromHelper: Bool = false) {
        log.append(LogEntry(kind: kind, text: text, fromHelper: fromHelper))
        let overflow = log.count - Self.maxLogEntries
        if overflow > 0 {
            log.removeFirst(overflow)
        }
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}
