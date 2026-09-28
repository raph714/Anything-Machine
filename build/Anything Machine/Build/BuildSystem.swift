import Foundation
import Observation
import os

extension Logger {
    static let anythingMachine = Logger(subsystem: "raphaeldefranco.Anything-Machine", category: "build")
}

enum BuildPhase: Equatable {
    case idle
    case checking(AgentKind)
    case specifying(AgentKind)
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
    /// What this operation has spent so far, added up from the runs it has made.
    var costUSD = 0.0

    func summary(now: Date) -> String {
        var parts = ["\(toolCalls) tool \(toolCalls == 1 ? "call" : "calls")"]
        let totalInput = inputTokens + cachedInputTokens
        if totalInput > 0 {
            parts.append("\(Self.compact(totalInput)) tokens in (\(Self.compact(cachedInputTokens)) cached)")
        }
        if outputTokens > 0 {
            parts.append("\(Self.compact(outputTokens)) out")
        }
        if costUSD > 0 {
            parts.append(String(format: "$%.2f", costUSD))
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

    /// True once an operation has spent its budget. Checked between runs, so a run in flight always finishes.
    /// The operation then stops and says how to carry on, rather than working through a whole allowance unasked.
    private func budgetSpent(_ project: Project) -> Bool {
        let budget = project.state.budgetUSD
        guard budget > 0, let spent = runStats?.costUSD, spent >= budget else { return false }
        return true
    }

    private func reportBudgetStop(_ project: Project, what: String, remaining: Int) {
        let spent = runStats?.costUSD ?? 0
        append(.warning, String(
            format: "Stopped after spending $%.2f, the budget for one operation. %d %@ left. Choose %@ again to carry on, or raise the budget in the project file.",
            spent, remaining, remaining == 1 ? "line is" : "lines are", what
        ))
        statusMessage = String(format: "Stopped at $%.2f: %d left", spent, remaining)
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
        // Built lines whose text, or the text around them, changed since their spec was written. Their spec is worked
        // out again, and they are only built again if it comes out different from the spec their code was built from.
        let staleSpecs = explicitTargets == nil && !buildIsEmpty
            ? activeLines.filter { line in
                guard line.node.status == .implemented,
                      let spec = project.spec.entry(for: line.node.lineID, in: line.file.relativePath)
                else { return false }
                return spec.sourceHash != SpecStore.sourceHash(of: line.node)
            }
            : []
        // Starting the product follows from what's in the build folder, so the app writes that script itself
        // whenever it recognizes the product. Only an unfamiliar one is left for the build to write.
        let writtenLauncher = Launcher.write(for: project.buildURL, named: project.name, to: project.runScriptURL)
        let launcherMissing = writtenLauncher == nil && !fm.fileExists(atPath: project.runScriptURL.path)

        log.removeAll()
        let duplicates = project.duplicateLines
        guard duplicates.isEmpty else {
            append(.error, "Nothing was built, because some lines are copies of other lines. Other lines link to a line by its text, so change each copy to refer to the original instead, like \"see permissions\".")
            for line in duplicates {
                append(.error, "\(line.file.relativePath): \(line.node.text)")
            }
            statusMessage = "Duplicate lines"
            return false
        }
        guard !targets.isEmpty || !removed.isEmpty || !staleSpecs.isEmpty || (launcherMissing && !activeLines.isEmpty) else {
            append(.success, activeLines.isEmpty ? "There are no instructions to build yet." : "Everything is up to date.")
            statusMessage = activeLines.isEmpty ? "Nothing to build" : "Up to date"
            return !activeLines.isEmpty && project.nodesWithIssues.isEmpty
        }

        if buildIsEmpty && activeLines.contains(where: { $0.node.status == .implemented }) {
            append(.info, "The build folder is empty, so every line will be built again.")
        }

        stopRequested = false
        runStats = RunStats(startedAt: Date())

        // Every line is specified from the instructions alone before any code is written or deleted, so the spec
        // can't be shaped by code that already exists. Lines the spec run has a question about aren't built.
        let needingSpec = targets.filter { target in
            project.spec.entry(for: target.node.lineID, in: target.file.relativePath)?.sourceHash
                != SpecStore.sourceHash(of: target.node)
        } + staleSpecs
        if !needingSpec.isEmpty {
            guard let unspecified = await performSpec(needingSpec, project: project) else {
                revert(targets)
                finishPhase()
                return false
            }
            targets.removeAll { unspecified.contains($0.node.lineID) }

            // Code is addressed by the spec it was built from, so a re-specified line is built again only when its
            // spec came out different. The rest keep the code they have, however much their wording moved around.
            let rebuilds = project.linesNeedingRebuild.filter { line in
                !unspecified.contains(line.node.lineID) && !targets.contains { $0.node === line.node }
            }
            for line in rebuilds {
                line.node.status = .unimplemented
                append(.info, "“\(line.node.text)” means something different now, so it's built again")
            }
            targets += rebuilds
            let unchanged = staleSpecs.count - rebuilds.filter { line in staleSpecs.contains { $0.node === line.node } }.count
            if unchanged > 0 {
                append(.info, "\(unchanged) \(unchanged == 1 ? "line means" : "lines mean") the same as before, so their code stays as it is")
            }
        }

        // Nothing is deleted or built from a spec the author hasn't read. The build stops here and picks up where it
        // left off once they accept, so a misread line costs a glance instead of a build.
        let pending = project.state.specsNeedApproval ? targets.filter { target in
            project.spec.entry(for: target.node.lineID, in: target.file.relativePath)?.isApproved != true
        } : []
        if !pending.isEmpty {
            revert(targets)
            for line in pending {
                append(.info, "Waiting for you: “\(line.node.text)”")
            }
            statusMessage = "\(pending.count) \(pending.count == 1 ? "spec" : "specs") waiting for you"
            append(.warning, "Read what \(pending.count == 1 ? "this line means" : "these lines mean") in the inspector, accept it, then build again. Nothing has been changed.")
            finishPhase()
            return false
        }

        // Targets rewritten since their code was built. Their old code is deleted before the new text is built.
        let replaced: [RemovedLine] = buildIsEmpty ? [] : targets.compactMap { target in
            guard let entry = project.map.entry(for: target.node.lineID, in: target.file.relativePath),
                  entry.builtText != target.node.text || entry.specHash != project.spec.entry(for: target.node.lineID, in: target.file.relativePath)?.hash,
                  !entry.code.isEmpty
            else { return nil }
            return RemovedLine(instructionPath: target.file.relativePath, lineID: target.node.lineID, entry: entry)
        }

        phase = .building(agent)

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

        if let writtenLauncher {
            append(.info, "Wrote the launcher for \(writtenLauncher.label)")
        }
        statusMessage = "Building with \(agent.displayName)…"
        append(.info, targets.isEmpty
            ? "Writing the launcher with \(agent.displayName)"
            : "Building \(targets.count) changed \(targets.count == 1 ? "line" : "lines") with \(agent.displayName)")
        try? fm.removeItem(at: project.reportURL)

        let run = await runAgent(
            prompt: BuildPrompt.make(project: project, targets: targets, focused: explicitTargets != nil, writesLauncher: writtenLauncher == nil),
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

        guard let report = await readBuildReport(targets: targets, stamp: stamp, project: project) else {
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
        noticeCollateralChanges(built: outcome.built, project: project)
        finishPhase()

        // A line is implemented once its cases hold, so what was just built is checked against them straight away.
        guard !outcome.built.isEmpty, !stopRequested else { return outcome.succeeded }
        let verified = await performVerify(outcome.built, afterBuild: true)
        return outcome.succeeded && verified
    }

    /// Has the agent write what each line means and the cases that prove it, from the instructions alone: the run
    /// works in an empty folder, so it has no product to read. Returns the lines it couldn't specify, or nil if it
    /// didn't finish. A line it has a question about gets that question as its problem and isn't built.
    private func performSpec(_ lines: [InstructionLine], project: Project) async -> Set<String>? {
        let agent = project.state.agent
        phase = .specifying(agent)
        let batches = VerifyPrompt.batches(for: lines)
        statusMessage = "Working out what \(lines.count) \(lines.count == 1 ? "line means" : "lines mean")…"
        append(.info, "Writing the spec for \(lines.count) \(lines.count == 1 ? "line" : "lines") with \(agent.displayName), from the instructions alone")
        try? FileManager.default.createDirectory(at: project.spec.folder, withIntermediateDirectories: true)

        var unspecified: Set<String> = []
        var changes: [(instructionPath: String, lineID: String, spec: LineSpec?)] = []
        for (index, batch) in batches.enumerated() {
            if budgetSpent(project) {
                let left = batches.dropFirst(index).flatMap { $0 }
                for line in left { unspecified.insert(line.node.lineID) }
                reportBudgetStop(project, what: "Build", remaining: left.count)
                break
            }
            guard let report = await readLines(batch, project: project) else { return nil }
            // A second reading, written without seeing the first. Where two readings of the same line describe
            // different products, the line left that open, and no amount of care in one run would have caught it.
            guard let second = await readLines(batch, project: project) else { return nil }
            let disagreements = await compareReadings(batch, first: report, second: second, project: project)
            for line in batch {
                let reported = report.nodes.first { $0.id == line.node.lineID }
                let cases = reported?.cases ?? []
                if let question = disagreements[line.node.lineID] {
                    unspecified.insert(line.node.lineID)
                    line.node.status = .unimplemented
                    line.node.issue = question
                    line.node.isBug = false
                    append(.warning, "Two readings of “\(line.node.text)” describe different products — \(question)")
                    continue
                }
                if let question = reported?.question, !question.isEmpty {
                    unspecified.insert(line.node.lineID)
                    line.node.status = .unimplemented
                    line.node.issue = question
                    line.node.isBug = false
                    append(.warning, "\(line.node.text) — \(question)")
                    continue
                }
                guard !cases.isEmpty else {
                    unspecified.insert(line.node.lineID)
                    line.node.status = .unimplemented
                    line.node.issue = "\(agent.displayName) didn't say what this line means, so it wasn't built."
                    line.node.isBug = false
                    append(.warning, "No spec for “\(line.node.text)”, so it wasn't built.")
                    continue
                }
                changes.append((
                    line.file.relativePath,
                    line.node.lineID,
                    LineSpec(
                        behavior: reported?.behavior ?? [],
                        cases: cases,
                        sourceHash: SpecStore.sourceHash(of: line.node),
                        date: Date(),
                        // Taken as read unless the author asked to see specs first. It stays in the inspector either way.
                        approvedDate: project.state.specsNeedApproval ? nil : Date()
                    )
                ))
                // The line reads clearly now, so a question an earlier reading asked about it is answered and goes.
                // A reported bug stays: that's about the product, not about what the line means.
                if !line.node.isBug {
                    line.node.issue = nil
                }
                append(.info, "“\(line.node.text)” — \(cases.count) \(cases.count == 1 ? "case" : "cases")")
            }
        }
        project.spec.update(changes)
        return unspecified
    }

    /// A report an agent wrote somewhere other than where it was asked to. A path with spaces comes back escaped
    /// often enough that the work is worth rescuing: the file is read, and a folder that only exists because of the
    /// escaping is removed with it.
    private func rescueMisplacedReport(named name: String, project: Project) -> AgentReport? {
        let fm = FileManager.default
        let parent = project.rootURL.deletingLastPathComponent()
        let roots = [project.rootURL, project.buildURL, parent, parent.deletingLastPathComponent()]
        for root in roots {
            // Hidden folders included: the report belongs in `.anything`, and that's where a stray copy lands too.
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            var checked = 0
            for case let url as URL in walker {
                checked += 1
                if checked > 4000 { break }
                guard url.lastPathComponent == name,
                      url.standardizedFileURL != project.verifyReportURL.standardizedFileURL,
                      url.standardizedFileURL != project.reportURL.standardizedFileURL,
                      let report = AgentReport.read(from: url), !report.nodes.isEmpty
                else { continue }
                append(.warning, "The report was written to \(url.path) instead of where it was asked for. Using it from there.")
                cleanUpStray(at: url, project: project)
                return report
            }
        }
        return nil
    }

    /// Removes a stray report, along with the folder an escaped path invented for it: a backslash in a folder's name
    /// is the mark of one. Only a folder that holds nothing but that report, and no part of the project, is removed.
    private func cleanUpStray(at url: URL, project: Project) {
        let fm = FileManager.default
        // The highest folder above the report whose own name carries a backslash is where the escaping started.
        var invented: URL?
        var folder = url.deletingLastPathComponent()
        while folder.pathComponents.count > 1 {
            if folder.lastPathComponent.contains("\\") { invented = folder }
            folder = folder.deletingLastPathComponent()
        }
        guard let invented,
              !project.rootURL.path.hasPrefix(invented.path),
              !project.buildURL.path.hasPrefix(invented.path)
        else {
            try? fm.removeItem(at: url)
            return
        }
        let inside = (fm.enumerator(at: invented, includingPropertiesForKeys: [.isRegularFileKey])?
            .compactMap { $0 as? URL }
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true }) ?? []
        guard inside.count == 1, inside.first?.lastPathComponent == url.lastPathComponent else {
            try? fm.removeItem(at: url)
            return
        }
        try? fm.removeItem(at: invented)
        append(.info, "Removed \(invented.path), which only existed because the path was escaped.")
    }

    /// The build's report, asking once for it again when what the build wrote isn't in a shape the app can read.
    /// The work is already in the product by then, so treating an unreadable report as "nothing was built" would
    /// throw it away and build everything a second time.
    private func readBuildReport(targets: [InstructionLine], stamp: String, project: Project) async -> AgentReport? {
        let found = try? String(contentsOf: project.reportURL, encoding: .utf8)
        if let report = AgentReport.read(from: project.reportURL), !report.nodes.isEmpty {
            return report
        }
        guard !targets.isEmpty, !stopRequested else { return nil }

        let agent = project.state.agent
        append(.warning, found == nil
            ? "\(agent.displayName) didn't write a build report. Asking for one."
            : "\(agent.displayName) wrote a build report the app can't read. Asking for it again in the right shape.")
        statusMessage = "Asking \(agent.displayName) for the build report…"
        try? FileManager.default.removeItem(at: project.reportURL)

        let run = await runAgent(
            prompt: ReportPrompt.make(project: project, targets: targets, found: found),
            logName: "report-\(stamp)",
            workingDirectory: project.buildURL,
            additionalDirectories: [project.metadataURL],
            access: .edit(canRunCommands: project.state.agentCanRunCommands),
            effort: .low,
            sharedContext: AnythingMachinePrompt.shared(project),
            deniedTools: oldCodeSources(project)
        )
        guard run != nil, !stopRequested else { return nil }
        guard let report = AgentReport.read(from: project.reportURL), !report.nodes.isEmpty else {
            append(.error, "The report still isn't readable. The lines stay unimplemented, and the next build starts from the code that's there.")
            return nil
        }
        return report
    }

    /// Lines the build didn't set out to change, whose own code changed anyway. Their code is no longer the code that
    /// passed, so they go back to needing a check rather than being taken on trust. Code elsewhere in the same file
    /// doesn't count: a line owns its own lines, not the files they sit in.
    private func noticeCollateralChanges(built: [InstructionLine], project: Project) {
        let builtIDs = Set(built.map { $0.node.lineID })
        var touched: [InstructionLine] = []
        for line in project.activeLines {
            guard !builtIDs.contains(line.node.lineID),
                  line.node.status == .implemented,
                  let recorded = line.node.verification?.codeHash,
                  project.codeHash(of: line) != recorded
            else { continue }
            line.node.verification = nil
            touched.append(line)
        }
        guard !touched.isEmpty else { return }
        append(.warning, "The build also changed code belonging to \(touched.count) \(touched.count == 1 ? "line it wasn't building" : "lines it wasn't building"). \(touched.count == 1 ? "It needs" : "They need") verifying again: \(touched.map { "“\($0.node.text)”" }.joined(separator: ", "))")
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

    /// One reading of what the lines mean, from the instructions alone.
    private func readLines(_ batch: [InstructionLine], project: Project) async -> SpecReport? {
        let agent = project.state.agent
        let run = await runAgent(
            prompt: SpecPrompt.make(project: project, lines: batch),
            logName: "spec-\(Self.timestamp())",
            workingDirectory: project.spec.folder,
            additionalDirectories: [],
            access: .readOnly,
            sharedContext: AnythingMachinePrompt.shared(project, includingMap: false)
        )
        guard run != nil, !stopRequested else {
            append(.warning, stopRequested ? "Build stopped." : "The run that works out what the lines mean didn't start.")
            statusMessage = stopRequested ? "Build stopped" : "Build failed"
            return nil
        }
        guard let report = run?.finalMessage.flatMap(SpecReport.parse(message:)) else {
            append(.error, "\(agent.displayName) didn't say what the lines mean, so nothing was built.")
            statusMessage = "Build failed"
            return nil
        }
        return report
    }

    /// Asks whether the two readings describe the same product. Returns a question for each line where they don't.
    private func compareReadings(_ batch: [InstructionLine], first: SpecReport, second: SpecReport, project: Project) async -> [String: String] {
        let readings: [(line: InstructionLine, first: LineSpec, second: ReportedSpec)] = batch.compactMap { line in
            guard let a = first.nodes.first(where: { $0.id == line.node.lineID }), let cases = a.cases, !cases.isEmpty,
                  let b = second.nodes.first(where: { $0.id == line.node.lineID }), !(b.cases ?? []).isEmpty
            else { return nil }
            let spec = LineSpec(behavior: a.behavior ?? [], cases: cases, sourceHash: "", date: Date())
            return (line, spec, b)
        }
        guard !readings.isEmpty, !stopRequested else { return [:] }

        let run = await runAgent(
            prompt: SpecComparePrompt.make(project: project, readings: readings),
            logName: "compare-\(Self.timestamp())",
            workingDirectory: project.spec.folder,
            additionalDirectories: [],
            access: .readOnly,
            effort: .low,
            sharedContext: AnythingMachinePrompt.shared(project, includingMap: false)
        )
        guard let report = run?.finalMessage.flatMap(SpecReport.parse(message:)) else {
            append(.warning, "The two readings couldn't be compared, so the first one is used as it is.")
            return [:]
        }
        var questions: [String: String] = [:]
        for node in report.nodes where node.question?.isEmpty == false {
            questions[node.id] = node.question
        }
        return questions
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
                let specHash = project.spec.entry(for: line.node.lineID, in: line.file.relativePath)?.hash
                mapChanges.append((line.file.relativePath, line.node.lineID, MapEntry(builtText: line.node.text, code: code, specHash: specHash)))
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
        if afterBuild, budgetSpent(project) {
            append(.info, "Over budget, but checking what the build made anyway: that check is what decides whether it counts.")
        }
        for (index, batch) in batches.enumerated() {
            if !afterBuild, budgetSpent(project) {
                let remaining = batches.dropFirst(index).reduce(0) { $0 + $1.count }
                reportBudgetStop(project, what: "Verify", remaining: remaining)
                break
            }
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
            sharedContext: AnythingMachinePrompt.shared(project),
            // Reading mapped code and judging cases against it is work a small model does well, and checking the
            // whole tree costs more than anything else the app does.
            model: depth == .review ? project.state.reviewModel : nil
        )

        let report = AgentReport.read(from: project.verifyReportURL) ?? rescueMisplacedReport(named: "verify-report.json", project: project)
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
        var snapshotChanges: [(instructionPath: String, lineID: String, snapshot: LineSnapshot?)] = []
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
                node.verification = Verification(
                    result: .passed,
                    evidence: evidence,
                    date: now,
                    codeHash: ProjectMap.codeHash(of: entry.locations ?? project.map.entry(for: node.lineID, in: line.file.relativePath)?.code ?? [], buildURL: project.buildURL)
                )
                // What the product was seen doing, kept for the next check to compare against.
                if let observations = entry.observations, !observations.isEmpty,
                   let specHash = project.spec.entry(for: node.lineID, in: line.file.relativePath)?.hash {
                    snapshotChanges.append((line.file.relativePath, node.lineID, LineSnapshot(observations: observations, specHash: specHash, date: now)))
                }
                // Behavior that moved while the line kept asking for the same thing: the author decides what to do.
                if let changed = entry.changed, !changed.isEmpty {
                    node.issue = "The product does something different from the last check, and no change to this line asked for it: \(changed)"
                    node.isBug = false
                    append(.warning, "\(node.text) — behavior changed since the last check: \(changed)")
                }
                let existing = project.map.entry(for: node.lineID, in: line.file.relativePath)
                // Verifying doesn't change what the code was built from, so the spec it's addressed by carries over.
                mapChanges.append((line.file.relativePath, node.lineID, MapEntry(
                    builtText: node.text,
                    code: entry.locations ?? existing?.code ?? [],
                    specHash: existing?.specHash ?? project.spec.entry(for: node.lineID, in: line.file.relativePath)?.hash
                )))
                tally.passed += 1
            default:
                node.status = .unimplemented
                node.issue = evidence.isEmpty ? "Verification failed." : "Verification failed: \(evidence)"
                node.verification = Verification(result: .failed, evidence: evidence, date: now)
                tally.failed += 1
            }
        }
        project.map.update(mapChanges, buildURL: project.buildURL)
        project.snapshot.update(snapshotChanges)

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
        deniedTools: [String] = [],
        model: String? = nil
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
        let arguments = agent.arguments(workingDirectory: workingDirectory, additionalDirectories: additionalDirectories, access: access, effort: effort, allowsHelpers: allowsHelpers, systemPromptFile: systemPromptFile, deniedTools: deniedTools, model: model)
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
                    if let cost = usage.costUSD {
                        runStats?.costUSD += cost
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
