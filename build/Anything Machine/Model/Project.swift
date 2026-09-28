import AppKit
import Foundation
import Observation
import os

enum ProjectError: LocalizedError {
    case notAProject(URL)
    case missingFolder(URL)

    var errorDescription: String? {
        switch self {
        case .notAProject(let url):
            "“\(url.lastPathComponent)” isn't an Anything Machine project."
        case .missingFolder(let url):
            "The project's folder “\(url.path)” doesn't exist."
        }
    }
}

/// A line together with the instruction file it's in.
typealias InstructionLine = (file: InstructionFile, node: AMNode)

/// A line that the map says owns part of a product file.
struct TracedLine: Identifiable {
    let instructionPath: String
    let lineID: String
    /// The line's current text, or its text when built if the line no longer exists.
    let text: String
    let locations: [CodeLocation]
    let file: InstructionFile?
    /// Nil when the line was removed and its code hasn't been cleaned up yet.
    let node: AMNode?

    var id: String { "\(instructionPath)#\(lineID)" }
}

/// An Anything Machine project: a `.amproj` file that references a folder of `.am` instruction files.
/// Build logs, the map, and agent reports live in `.anything/` inside that folder.
@Observable
final class Project {
    static let fileExtension = "amproj"

    let fileURL: URL
    let rootURL: URL
    private(set) var files: [InstructionFile] = []
    /// The file or folder selected in the navigator.
    var selectedURL: URL?
    private(set) var state: ProjectState
    let editor = EditorState()
    let fileTree: FileTree
    let map: ProjectMap
    /// What each line means and the cases it must satisfy, written before any code.
    let spec: SpecStore
    /// What the product was last seen doing for each line, so behavior that changes on its own gets noticed.
    let snapshot: SnapshotStore
    private(set) var build: BuildSystem!
    private(set) var loadErrors: [String] = []
    private(set) var lastSaveError: String?
    var isShowingNewFile = false
    var isShowingAgentSettings = false
    var isShowingUsage = false

    @ObservationIgnored private var lastStateData: Data?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var watcher: FolderWatcher?

    var name: String { fileURL.deletingPathExtension().lastPathComponent }
    var metadataURL: URL { rootURL.appending(path: ".anything", directoryHint: .isDirectory) }
    var logsURL: URL { metadataURL.appending(path: "logs", directoryHint: .isDirectory) }

    /// The product: everything the agent builds, including data the product saves.
    /// Usually `build/`, or an existing folder the project was imported from.
    var buildURL: URL {
        let folder = state.buildFolder
        let url = folder.hasPrefix("/")
            ? URL(fileURLWithPath: folder, isDirectory: true)
            : rootURL.appending(path: folder, directoryHint: .isDirectory)
        return url.standardizedFileURL
    }

    /// True when the product and the instructions share one folder.
    var buildIsProjectFolder: Bool { buildURL.path == rootURL.path }

    var buildIsInsideProjectFolder: Bool {
        buildIsProjectFolder || buildURL.path.hasPrefix(rootURL.path + "/")
    }

    /// The launcher the agent writes. It lives with the project's metadata so it can't collide with the product's own files.
    var runScriptURL: URL { metadataURL.appending(path: "run.sh") }

    /// Where the agent writes its build report.
    var reportURL: URL { metadataURL.appending(path: "am-report.json") }

    /// Where the verifying agent writes its report.
    var verifyReportURL: URL { metadataURL.appending(path: "verify-report.json") }

    /// Scratch space for verification, so it never has to write into the product.
    var verifyScratchURL: URL { metadataURL.appending(path: "verify", directoryHint: .isDirectory) }

    var selectedFile: InstructionFile? {
        selectedURL.flatMap(instructionFile(at:))
    }

    init(fileURL: URL) throws {
        let file = fileURL.standardizedFileURL.resolvingSymlinksInPath()
        guard let data = try? Data(contentsOf: file),
              let decoded = try? ProjectState.decode(from: data),
              decoded.format == ProjectState.formatIdentifier
        else { throw ProjectError.notAProject(file) }

        let root = file.deletingLastPathComponent()
            .appending(path: decoded.folder, directoryHint: .isDirectory)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ProjectError.missingFolder(root)
        }

        self.fileURL = file
        rootURL = root
        state = decoded
        lastStateData = data
        fileTree = FileTree(url: root)
        map = ProjectMap(folder: root.appending(path: ".anything/map", directoryHint: .isDirectory))
        spec = SpecStore(folder: root.appending(path: ".anything/spec", directoryHint: .isDirectory))
        snapshot = SnapshotStore(folder: root.appending(path: ".anything/snapshot", directoryHint: .isDirectory))

        // Early projects kept build products hidden in .anything/build.
        let fm = FileManager.default
        let legacyBuild = root.appending(path: ".anything/build", directoryHint: .isDirectory)
        let buildFolder = root.appending(path: "build", directoryHint: .isDirectory)
        if fm.fileExists(atPath: legacyBuild.path) && !fm.fileExists(atPath: buildFolder.path) {
            try? fm.moveItem(at: legacyBuild, to: buildFolder)
        }

        build = BuildSystem(project: self)
        loadFiles()
        selectedURL = files.first?.url
        watcher = FolderWatcher(url: root) { [weak self] paths in
            self?.filesChanged(paths)
        }
    }

    // MARK: Opening and creating

    /// Opens a project file. A folder is only accepted when it holds a project file,
    /// or is an early folder-based project that can be upgraded to one.
    static func open(_ url: URL) throws -> Project {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw ProjectError.notAProject(url)
        }
        guard isDirectory.boolValue else { return try Project(fileURL: url) }
        if let file = projectFiles(in: url).first {
            return try Project(fileURL: file)
        }
        return try upgradeLegacyFolder(url)
    }

    /// Creates a folder holding a project file and a starter instruction file. Returns the project file.
    static func create(at folder: URL) throws -> URL {
        let fm = FileManager.default
        if !projectFiles(in: folder).isEmpty {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: folder.path])
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        let main = folder.appending(path: "main.\(AMFormat.fileExtension)")
        if !fm.fileExists(atPath: main.path) {
            let starter = """
            hello world
            \ta command line program
            \t\twhen it runs, it greets the person running it by name
            \t\tif it doesn't know their name, it asks for it

            """
            try starter.write(to: main, atomically: true, encoding: .utf8)
        }

        var state = ProjectState()
        state.agent = .preferred
        let file = folder.appending(path: "\(folder.lastPathComponent).\(fileExtension)")
        try state.encoded().write(to: file, options: .atomic)
        return file
    }

    private static func projectFiles(in folder: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == fileExtension }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Early projects were plain folders with their state in `.anything/project.json`.
    private static func upgradeLegacyFolder(_ folder: URL) throws -> Project {
        let legacy = folder.appending(path: ".anything/project.json")
        guard let data = try? Data(contentsOf: legacy),
              var state = try? ProjectState.decode(from: data)
        else { throw ProjectError.notAProject(folder) }

        state.format = ProjectState.formatIdentifier
        state.folder = "."
        let file = folder.appending(path: "\(folder.lastPathComponent).\(fileExtension)")
        try state.encoded().write(to: file, options: .atomic)
        try? FileManager.default.removeItem(at: legacy)
        return try Project(fileURL: file)
    }

    // MARK: Instruction files

    private func loadFiles() {
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return }

        var found: [InstructionFile] = []
        var errors: [String] = []
        for case let url as URL in enumerator {
            if !buildIsProjectFolder && url.standardizedFileURL.resolvingSymlinksInPath().path == buildURL.path {
                enumerator.skipDescendants()
                continue
            }
            guard url.pathExtension == AMFormat.fileExtension else { continue }
            let relative = relativePath(for: url)
            do {
                found.append(try InstructionFile(url: url, relativePath: relative, state: state.files[relative]))
            } catch {
                errors.append("\(relative): \(error.localizedDescription)")
            }
        }
        files = found.sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        loadErrors = errors
        ensureUniqueLineIDs()
        moveLegacyBuiltFilesIntoMap()
    }

    /// Re-reads every instruction file from disk, keeping line IDs and statuses, and the selection when possible.
    func reload() {
        save()
        clearUndoHistory()
        loadFiles()
        map.reload()
        spec.reload()
        snapshot.reload()
        fileTree.refresh()
        if let selectedURL, !FileManager.default.fileExists(atPath: selectedURL.path) {
            self.selectedURL = files.first?.url
        }
        save()
    }

    func instructionFile(at url: URL) -> InstructionFile? {
        let path = url.standardizedFileURL.path
        return files.first { $0.url.standardizedFileURL.path == path }
    }

    /// Keeps the navigator, the instruction files and the map in step with changes made outside the app,
    /// such as an agent writing code, new `.am` files, or someone editing a file in another editor.
    private func filesChanged(_ paths: [String]) {
        fileTree.refresh()
        if paths.contains(where: { $0.contains("/.anything/map/") }) {
            map.reload()
        }
        if paths.contains(where: { $0.contains("/.anything/spec/") }) {
            spec.reload()
        }
        if paths.contains(where: { $0.contains("/.anything/snapshot/") }) {
            snapshot.reload()
        }

        var listChanged = false
        for path in Set(paths) where path.hasSuffix(".\(AMFormat.fileExtension)") {
            let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
            let exists = FileManager.default.fileExists(atPath: url.path)
            let loaded = files.firstIndex { $0.url.standardizedFileURL.path == url.path }
            if exists, let loaded {
                reloadIfChangedOnDisk(files[loaded])
            } else if exists, isInstructionLocation(url) {
                let relative = relativePath(for: url)
                if let file = try? InstructionFile(url: url, relativePath: relative, state: state.files[relative]) {
                    files.append(file)
                    listChanged = true
                }
            } else if !exists, let loaded {
                files.remove(at: loaded)
                listChanged = true
            }
        }

        guard listChanged else { return }
        files.sort { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        ensureUniqueLineIDs()
        if selectedURL == nil || (selectedURL.map { !FileManager.default.fileExists(atPath: $0.path) } ?? false) {
            selectedURL = files.first?.url
        }
    }

    /// Files that changed on disk while an agent was running, waiting to be reloaded.
    @ObservationIgnored private var deferredReloads: Set<String> = []

    /// Reloads files that changed on disk while an agent was running.
    func reloadFilesChangedWhileBusy() {
        guard !deferredReloads.isEmpty else { return }
        let paths = deferredReloads
        deferredReloads = []
        for path in paths {
            guard let file = files.first(where: { $0.relativePath == path }) else { continue }
            reloadIfChangedOnDisk(file)
        }
    }

    private func reloadIfChangedOnDisk(_ file: InstructionFile) {
        guard file.changedOnDisk else { return }
        // A run holds on to the lines it's working on, so wait for it to finish before replacing them.
        if build.isBusy {
            if deferredReloads.insert(file.relativePath).inserted {
                Logger.anythingMachine.info("\(file.relativePath, privacy: .public) changed on disk during a run; reloading when it finishes")
            }
            return
        }
        if file.hasUnsavedText {
            let alert = NSAlert()
            alert.messageText = "“\(file.relativePath)” changed on disk"
            alert.informativeText = "You have edits to this file in the app that haven't been saved yet. Keep your version, or load the one on disk?"
            alert.addButton(withTitle: "Keep My Version")
            alert.addButton(withTitle: "Load from Disk")
            if alert.runModal() == .alertFirstButtonReturn {
                save()
                return
            }
        }
        do {
            try file.reloadFromDisk()
            clearUndoHistory()
            ensureUniqueLineIDs()
            Logger.anythingMachine.info("Reloaded \(file.relativePath, privacy: .public) after it changed on disk")
            save()
        } catch {
            loadErrors.append("\(file.relativePath): \(error.localizedDescription)")
        }
    }

    private func isInstructionLocation(_ url: URL) -> Bool {
        let relative = relativePath(for: url)
        guard url.path.hasPrefix(rootURL.path + "/"),
              !relative.split(separator: "/").contains(where: { $0.hasPrefix(".") })
        else { return false }
        return buildIsProjectFolder || !url.path.hasPrefix(buildURL.path + "/")
    }

    private func relativePath(for url: URL) -> String {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let rootPath = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        return path.hasPrefix(rootPath) ? String(path.dropFirst(rootPath.count)) : url.lastPathComponent
    }

    /// Line IDs are random, so a collision is unlikely, but agents and the map rely on them being unique.
    private func ensureUniqueLineIDs() {
        var seen = Set<String>()
        for file in files {
            for node in file.allNodes {
                while seen.contains(node.lineID) {
                    node.lineID = AMNode.newLineID()
                }
                seen.insert(node.lineID)
            }
        }
    }

    /// Version 2 project files kept a plain list of built files per line. Those become map entries.
    private func moveLegacyBuiltFilesIntoMap() {
        var changes: [(instructionPath: String, lineID: String, entry: MapEntry?)] = []
        for file in files {
            for (lineID, paths) in file.legacyBuiltFiles {
                guard let node = file.node(withLineID: lineID), map.entry(for: lineID, in: file.relativePath) == nil else { continue }
                changes.append((file.relativePath, lineID, MapEntry(builtText: node.text, code: paths.map { CodeLocation(file: $0) })))
            }
            file.clearLegacyBuiltFiles()
        }
        map.update(changes, buildURL: buildURL)
    }

    @discardableResult
    func newFile(named rawName: String) throws -> InstructionFile {
        var name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { name = "untitled" }
        if !name.hasSuffix(".\(AMFormat.fileExtension)") { name += ".\(AMFormat.fileExtension)" }

        var url = rootURL.appending(path: name)
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            let base = (name as NSString).deletingPathExtension
            url = rootURL.appending(path: "\(base) \(counter).\(AMFormat.fileExtension)")
            counter += 1
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "".write(to: url, atomically: true, encoding: .utf8)

        let file = try InstructionFile(url: url, relativePath: relativePath(for: url), state: nil)
        files.append(file)
        files.sort { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        selectedURL = file.url
        fileTree.refresh()
        return file
    }

    /// Moves any file or folder in the project to the Trash.
    func moveToTrash(_ url: URL) throws {
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        let path = url.standardizedFileURL.path
        files.removeAll { $0.url.standardizedFileURL.path == path || $0.url.path.hasPrefix(path + "/") }
        if let selectedURL, !FileManager.default.fileExists(atPath: selectedURL.path) {
            self.selectedURL = files.first?.url
        }
        fileTree.refresh()
        save()
    }

    // MARK: Import

    /// Makes an existing folder this project's product and clears out the current instructions and map,
    /// so an agent can write new ones describing that folder. The folder's files stay where they are.
    /// Returns where the old instruction files ended up in the Trash.
    @discardableResult
    func beginImport(from folder: URL) throws -> [URL] {
        let folderURL = folder.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ProjectError.missingFolder(folderURL)
        }

        save()
        clearUndoHistory()
        var trashed: [URL] = []
        for file in files {
            var resulting: NSURL?
            try FileManager.default.trashItem(at: file.url, resultingItemURL: &resulting)
            if let resulting { trashed.append(resulting as URL) }
        }
        files = []
        state.files = [:]
        // The old map points at code for the old instructions. Keeping it would make the next build remove that code.
        map.removeAll()
        spec.removeAll()
        snapshot.removeAll()

        if folderURL.path == rootURL.path {
            state.buildFolder = "."
        } else if folderURL.path.hasPrefix(rootURL.path + "/") {
            state.buildFolder = String(folderURL.path.dropFirst(rootURL.path.count + 1))
        } else {
            state.buildFolder = folderURL.path
        }
        state.needsImport = true
        selectedURL = nil
        save()
        fileTree.refresh()

        Logger.anythingMachine.info("Import prepared: product folder \(self.state.buildFolder, privacy: .public), trashed \(trashed.count) instruction files")
        return trashed
    }

    /// Called after an agent has written instructions for an imported folder.
    /// The existing code is the implementation, so every line starts implemented. Verification fills in the map.
    func finishImport() {
        reload()
        for file in files {
            for node in file.activeNodes {
                node.status = .implemented
                node.issue = nil
            }
        }
        state.needsImport = false
        selectedURL = files.first?.url
        save()
    }

    // MARK: Settings

    func setAgent(_ agent: AgentKind) {
        state.agent = agent
        AgentKind.preferred = agent
        save()
    }

    func setAgentCanRunCommands(_ value: Bool) {
        state.agentCanRunCommands = value
        save()
    }

    func setSpecsNeedApproval(_ value: Bool) {
        state.specsNeedApproval = value
        // Turning it off takes the specs already waiting as read, so a build doesn't stop on them.
        if !value { approveSpecs() }
        save()
    }

    // MARK: Saving

    /// Call after any edit. Saves shortly after the last change.
    func didEdit() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    func save() {
        saveTask?.cancel()
        do {
            for file in files { try file.save() }

            var newState = state
            newState.version = ProjectState().version
            newState.files = Dictionary(files.map { ($0.relativePath, $0.currentState()) }, uniquingKeysWith: { first, _ in first })

            let data = try newState.encoded()
            if data != lastStateData {
                try data.write(to: fileURL, options: .atomic)
                lastStateData = data
                // Keep the in-memory copy in step with the file, so reloading restores the latest statuses.
                state = newState
            }

            let fm = FileManager.default
            try fm.createDirectory(at: metadataURL, withIntermediateDirectories: true)
            let ignore = metadataURL.appending(path: ".gitignore")
            if !fm.fileExists(atPath: ignore.path) {
                try "logs/\nverify/\n".write(to: ignore, atomically: true, encoding: .utf8)
            }
            lastSaveError = nil
        } catch {
            lastSaveError = error.localizedDescription
        }
    }

    // MARK: Lookup

    /// Finds a line on a primary branch by its permanent ID.
    func locate(lineID: String) -> InstructionLine? {
        for file in files {
            if let node = file.activeNodes.first(where: { $0.lineID == lineID }) {
                return (file, node)
            }
        }
        return nil
    }

    /// A line and the lines under it, which refine it, in document order. Inactive branches are left out.
    func linesInSubtree(of node: AMNode, in file: InstructionFile) -> [InstructionLine] {
        var lines: [InstructionLine] = []
        node.forEach { line in
            if !line.text.isEmpty { lines.append((file: file, node: line)) }
        }
        return lines
    }

    /// What a Build on one line should send: the lines in its subtree that still need building.
    /// When everything under it is already built, it's a deliberate rebuild of just that line.
    func linesToBuild(from node: AMNode, in file: InstructionFile) -> [InstructionLine] {
        let subtree = linesInSubtree(of: node, in: file)
        let needed = subtree.filter { $0.node.status != .implemented }
        return needed.isEmpty ? subtree.filter { $0.node === node } : needed
    }

    var activeLines: [InstructionLine] {
        files.flatMap { file in
            file.activeNodes.filter { !$0.text.isEmpty }.map { (file: file, node: $0) }
        }
    }

    var nodesWithIssues: [InstructionLine] {
        activeLines.filter { $0.node.issue != nil }
    }

    /// Lines whose text is the same as another line's, ignoring case. Other lines link to a line by its text, so a copy
    /// leaves them ambiguous: the copy should refer to the original instead, like "see permissions".
    var duplicateLines: [InstructionLine] {
        var counts: [String: Int] = [:]
        for line in activeLines { counts[line.node.text.lowercased(), default: 0] += 1 }
        return activeLines.filter { counts[$0.node.text.lowercased(), default: 0] > 1 }
    }

    /// Lines with a spec the author hasn't accepted yet. Nothing is built from these.
    var linesAwaitingApproval: [InstructionLine] {
        activeLines.filter { line in
            guard let entry = spec.entry(for: line.node.lineID, in: line.file.relativePath) else { return false }
            return !entry.isApproved && entry.sourceHash == SpecStore.sourceHash(of: line.node)
        }
    }

    /// Accepts the specs of the given lines, or of every line waiting.
    func approveSpecs(_ lines: [InstructionLine]? = nil) {
        let targets = lines ?? linesAwaitingApproval
        spec.approve(targets.map { (instructionPath: $0.file.relativePath, lineID: $0.node.lineID) })
    }

    /// Lines whose spec is missing or was written for different text, here or in the lines around them.
    var linesNeedingSpec: [InstructionLine] {
        activeLines.filter { line in
            spec.entry(for: line.node.lineID, in: line.file.relativePath)?.sourceHash != SpecStore.sourceHash(of: line.node)
        }
    }

    /// Implemented lines whose code was built from a different spec than the one they have now. Their text or the
    /// lines around them changed in a way that changed what they mean, so the code no longer matches.
    var linesNeedingRebuild: [InstructionLine] {
        activeLines.filter { line in
            guard line.node.status == .implemented,
                  let current = spec.entry(for: line.node.lineID, in: line.file.relativePath)
            else { return false }
            return map.entry(for: line.node.lineID, in: line.file.relativePath)?.specHash != current.hash
        }
    }

    /// Implemented lines that were never checked, or whose own code changed since the check that passed them.
    var linesNeedingVerification: [InstructionLine] {
        activeLines.filter { line in
            guard line.node.status == .implemented else { return false }
            guard let verification = line.node.verification else { return true }
            let code = map.entry(for: line.node.lineID, in: line.file.relativePath)?.code ?? []
            guard let recorded = verification.codeHash else {
                // Checked before the app recorded what the line's code looked like, so fall back to the file.
                return Set(code.map(\.file)).contains { map.isStale(productFile: $0, buildURL: buildURL) }
            }
            return ProjectMap.codeHash(of: code, buildURL: buildURL) != recorded
        }
    }

    /// A fingerprint of what one line's code looks like now.
    func codeHash(of line: InstructionLine) -> String? {
        let code = map.entry(for: line.node.lineID, in: line.file.relativePath)?.code ?? []
        return ProjectMap.codeHash(of: code, buildURL: buildURL)
    }

    /// Lines the map has code for that no longer exist on a primary branch. The next build removes their code.
    var removedLines: [RemovedLine] {
        let active = Dictionary(files.map { ($0.relativePath, Set($0.activeNodes.map(\.lineID))) }, uniquingKeysWith: { first, _ in first })
        return map.files
            .flatMap { instructionPath, mapFile in
                mapFile.lines.compactMap { lineID, entry in
                    (active[instructionPath]?.contains(lineID) ?? false)
                        ? nil
                        : RemovedLine(instructionPath: instructionPath, lineID: lineID, entry: entry)
                }
            }
            .sorted { ($0.instructionPath, $0.entry.builtText) < ($1.instructionPath, $1.entry.builtText) }
    }

    /// A product file's path relative to the build folder, or nil if it isn't in the product.
    func productPath(for url: URL) -> String? {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let base = buildURL.resolvingSymlinksInPath().path
        guard path.hasPrefix(base + "/") else { return nil }
        return String(path.dropFirst(base.count + 1))
    }

    /// The instruction lines behind a product file, traced through the map.
    func tracedLines(forProductFile productPath: String) -> [TracedLine] {
        map.lines(forProductFile: productPath).map { match in
            let file = files.first { $0.relativePath == match.instructionPath }
            let node = file?.activeNodes.first { $0.lineID == match.lineID }
            return TracedLine(
                instructionPath: match.instructionPath,
                lineID: match.lineID,
                text: node?.text ?? match.builtText,
                locations: match.locations,
                file: file,
                node: node
            )
        }
    }
}
