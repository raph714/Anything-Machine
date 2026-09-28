import Foundation
import Observation

/// One `.am` file in a project.
@Observable
final class InstructionFile: Identifiable, Hashable {
    let id = UUID()
    private(set) var url: URL
    private(set) var relativePath: String
    private(set) var root: AMNode
    private var lastSavedText: String
    /// Built files that a version 2 project file recorded, by line ID, waiting to move into the map.
    private(set) var legacyBuiltFiles: [String: [String]] = [:]

    var name: String { url.deletingPathExtension().lastPathComponent }

    init(url: URL, relativePath: String, state: FileState?) throws {
        self.url = url
        self.relativePath = relativePath
        let text = try String(contentsOf: url, encoding: .utf8)
        lastSavedText = text
        root = AMFormat.parse(text)
        guard let state else { return }
        if state.lines.isEmpty {
            applyLegacy(state)
        } else {
            // Opening the project: a line still marked in progress means a run was interrupted, so it needs building.
            apply(state.lines, afterInterruptedRun: true)
        }
    }

    nonisolated static func == (lhs: InstructionFile, rhs: InstructionFile) -> Bool { lhs.id == rhs.id }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(id) }

    // MARK: State

    /// Gives parsed lines their saved IDs and state. A line matches a record with the same parent and text.
    /// When a parent's leftover lines and leftover records line up one to one, they're edits made outside the app,
    /// so they keep their IDs but need building again. Anything else is a new line with a new ID.
    private func apply(_ records: [LineRecord], afterInterruptedRun: Bool) {
        var childrenByParent: [String: [LineRecord]] = [:]
        for record in records where record.alternateOf == nil {
            childrenByParent[record.parent ?? "", default: []].append(record)
        }
        var used = Set<String>()

        func match(_ children: [AMNode], parentID: String?) {
            var candidates = (childrenByParent[parentID ?? ""] ?? []).filter { !used.contains($0.id) }
            var unmatched: [AMNode] = []
            for child in children {
                if let index = candidates.firstIndex(where: { $0.text == child.text }) {
                    let record = candidates.remove(at: index)
                    restore(record, into: child, edited: false, afterInterruptedRun: afterInterruptedRun)
                    used.insert(record.id)
                } else {
                    unmatched.append(child)
                }
            }
            if !unmatched.isEmpty && unmatched.count == candidates.count {
                for (child, record) in zip(unmatched, candidates) {
                    restore(record, into: child, edited: true, afterInterruptedRun: afterInterruptedRun)
                    used.insert(record.id)
                }
            }
            for child in children {
                match(child.children, parentID: child.lineID)
            }
        }
        match(root.children, parentID: nil)

        // Inactive branches aren't in the .am file, so they're rebuilt from their records.
        for record in records where record.alternateOf != nil && !used.contains(record.id) {
            guard let slotID = record.alternateOf,
                  let slot = node(withLineID: slotID),
                  let parent = slot.parent
            else { continue }
            let branch = subtree(from: record, childrenByParent: childrenByParent, used: &used, afterInterruptedRun: afterInterruptedRun)
            branch.parent = parent
            slot.alternates.append(branch)
        }
    }

    private func subtree(from record: LineRecord, childrenByParent: [String: [LineRecord]], used: inout Set<String>, afterInterruptedRun: Bool) -> AMNode {
        let node = AMNode(text: record.text)
        restore(record, into: node, edited: false, afterInterruptedRun: afterInterruptedRun)
        used.insert(record.id)
        for child in childrenByParent[record.id] ?? [] where !used.contains(child.id) {
            node.addChild(subtree(from: child, childrenByParent: childrenByParent, used: &used, afterInterruptedRun: afterInterruptedRun))
        }
        return node
    }

    private func restore(_ record: LineRecord, into node: AMNode, edited: Bool, afterInterruptedRun: Bool) {
        node.lineID = record.id
        node.createdBy = record.createdBy
        node.createdAt = record.createdAt
        guard !edited else { return }
        node.status = (afterInterruptedRun && record.status == .inProgress) ? .unimplemented : record.status
        node.issue = record.issue
        node.isBug = record.isBug ?? false
        node.verification = record.verification
    }

    /// Reads a version 2 file state, which identified lines by a hash of their text.
    private func applyLegacy(_ state: FileState) {
        for record in state.legacyBranches {
            let parent = record.parentKey.isEmpty ? root : legacyNode(withKey: record.parentKey)
            guard let parent, let slot = parent.children.first(where: { $0.text == record.primaryText }) else { continue }
            for outline in record.alternates {
                guard let alternate = AMFormat.parse(outline).children.first else { continue }
                alternate.parent = parent
                slot.alternates.append(alternate)
            }
        }

        root.forEach(includingAlternates: true) { node in
            guard !node.isRoot,
                  let record = state.legacyNodes[AMNode.legacyKey(filePath: relativePath, path: node.path)]
            else { return }
            node.status = record.status == .inProgress ? .unimplemented : record.status
            node.issue = record.issue
            if let files = record.files, !files.isEmpty {
                legacyBuiltFiles[node.lineID] = files
            }
        }
    }

    private func legacyNode(withKey key: String) -> AMNode? {
        var match: AMNode?
        root.forEach(includingAlternates: true) { node in
            if match == nil, !node.isRoot, AMNode.legacyKey(filePath: relativePath, path: node.path) == key { match = node }
        }
        return match
    }

    func clearLegacyBuiltFiles() {
        legacyBuiltFiles = [:]
    }

    func currentState() -> FileState {
        var state = FileState()
        func emit(_ node: AMNode, parentID: String?, alternateOf: String?) {
            state.lines.append(LineRecord(
                id: node.lineID,
                parent: parentID,
                alternateOf: alternateOf,
                text: node.text,
                status: node.status,
                issue: node.issue,
                isBug: node.isBug ? true : nil,
                verification: node.verification,
                createdBy: node.createdBy,
                createdAt: node.createdAt
            ))
            for child in node.children {
                emit(child, parentID: node.lineID, alternateOf: nil)
            }
            for alternate in node.alternates {
                emit(alternate, parentID: parentID, alternateOf: node.lineID)
            }
        }
        for top in root.children {
            emit(top, parentID: nil, alternateOf: nil)
        }
        return state
    }

    // MARK: Disk

    var hasUnsavedText: Bool { AMFormat.serialize(root) != lastSavedText }

    /// True when the file on disk no longer matches what the app last read or wrote.
    var changedOnDisk: Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return text != lastSavedText
    }

    func save() throws {
        let text = AMFormat.serialize(root)
        guard text != lastSavedText else { return }
        try text.write(to: url, atomically: true, encoding: .utf8)
        lastSavedText = text
    }

    /// Re-reads the file, keeping the IDs and state of lines that are still there.
    /// Lines an agent is working on stay in progress; this isn't an interrupted run.
    func reloadFromDisk() throws {
        let snapshot = currentState()
        let text = try String(contentsOf: url, encoding: .utf8)
        lastSavedText = text
        root = AMFormat.parse(text)
        apply(snapshot.lines, afterInterruptedRun: false)
    }

    /// Replaces the tree with one built entirely from line records, as undo and redo do.
    func replaceTree(with records: [LineRecord], collapsedLineIDs: Set<String>) {
        var childrenByParent: [String: [LineRecord]] = [:]
        var alternatesBySlot: [String: [LineRecord]] = [:]
        for record in records {
            if let slot = record.alternateOf {
                alternatesBySlot[slot, default: []].append(record)
            } else {
                childrenByParent[record.parent ?? "", default: []].append(record)
            }
        }

        func build(_ record: LineRecord) -> AMNode {
            let node = AMNode(text: record.text, status: record.status, lineID: record.id)
            node.issue = record.issue
            node.isBug = record.isBug ?? false
            node.verification = record.verification
            node.createdBy = record.createdBy
            node.createdAt = record.createdAt
            node.isExpanded = !collapsedLineIDs.contains(record.id)
            for child in childrenByParent[record.id] ?? [] {
                node.addChild(build(child))
            }
            return node
        }

        func attachAlternates(_ node: AMNode) {
            for record in alternatesBySlot[node.lineID] ?? [] {
                let alternate = build(record)
                alternate.parent = node.parent
                node.alternates.append(alternate)
                alternate.children.forEach(attachAlternates)
            }
            node.children.forEach(attachAlternates)
        }

        let newRoot = AMNode(text: "")
        for record in childrenByParent[""] ?? [] {
            newRoot.addChild(build(record))
        }
        newRoot.children.forEach(attachAlternates)
        root = newRoot
    }

    /// Updates the tree to match text edited in the plain-text editor.
    /// Visible nodes are reconciled from the text; collapsed subtrees are preserved.
    func applyEditorText(_ newText: String, visibleRoot: AMNode) {
        let snapshot = currentState()
        let collapsedIDs = Set(allNodes.filter { !$0.isExpanded }.map(\.lineID))
        let visibleRows = EditorState.visibleRows(of: visibleRoot)
        let visibleIDSet = Set(visibleRows.map { $0.node.lineID })

        // Build a pool of matchable visible records
        var pool = snapshot.lines.filter { visibleIDSet.contains($0.id) && $0.alternateOf == nil }

        // Parse new text into (depth, text) pairs
        var rawLines = newText.components(separatedBy: "\n")
        // Text that ends in a newline splits into one empty piece at the end. That's the end of the text, not a line,
        // and taking it for one leaves an empty node behind after every edit.
        if rawLines.count > 1, rawLines.last?.isEmpty == true { rawLines.removeLast() }
        let parsed: [(depth: Int, text: String)] = rawLines.map { line in
            var d = 0
            var s = line[line.startIndex...]
            while s.first == "\t" { d += 1; s = s.dropFirst() }
            return (d, String(s))
        }

        // Match parsed lines to existing records, build new visible records
        var newVisibleRecords: [LineRecord] = []
        var parentStack: [String?] = []

        let rootParent: String? = visibleRoot.isRoot ? nil : visibleRoot.lineID
        for (depth, text) in parsed {
            // A blank line is the author's spacing while they work, not a node. It makes nothing, owns no code, and
            // says nothing about the lines around it, which keep the level they had.
            guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            while parentStack.count > depth { parentStack.removeLast() }

            let matchIdx = pool.firstIndex(where: { $0.text == text })
            let matched = matchIdx.map { pool.remove(at: $0) }

            let parentID: String? = depth == 0 ? rootParent : (parentStack.last ?? nil)

            let id = matched?.id ?? AMNode.newLineID()
            newVisibleRecords.append(LineRecord(
                id: id, parent: parentID, alternateOf: nil, text: text,
                status: matched?.status ?? .unimplemented,
                issue: matched?.issue, isBug: matched?.isBug,
                verification: matched?.verification,
                createdBy: matched?.createdBy, createdAt: matched?.createdAt
            ))

            // Re-attach invisible subtree for collapsed matched nodes
            if let m = matched, collapsedIDs.contains(m.id) {
                appendInvisibleSubtree(parentID: m.id, from: snapshot.lines, visibleIDSet: visibleIDSet, into: &newVisibleRecords)
            }

            parentStack.append(id)
        }

        let deletedIDs = Set(pool.map(\.id))
        let branches = snapshot.lines.filter { $0.alternateOf != nil }

        var finalRecords: [LineRecord]
        if visibleRoot.isRoot {
            finalRecords = newVisibleRecords + branches
        } else {
            let subtreeIDs = buildSubtreeSet(of: visibleRoot.lineID, from: snapshot.lines)
            let outside = snapshot.lines.filter { !subtreeIDs.contains($0.id) && $0.alternateOf == nil }
            finalRecords = outside + newVisibleRecords + branches
        }

        let newCollapsedIDs = collapsedIDs.subtracting(deletedIDs)
        replaceTree(with: finalRecords, collapsedLineIDs: newCollapsedIDs)
    }

    private func appendInvisibleSubtree(parentID: String, from records: [LineRecord], visibleIDSet: Set<String>, into result: inout [LineRecord]) {
        let kids = records.filter { $0.parent == parentID && !visibleIDSet.contains($0.id) && $0.alternateOf == nil }
        for kid in kids {
            result.append(kid)
            appendInvisibleSubtree(parentID: kid.id, from: records, visibleIDSet: visibleIDSet, into: &result)
        }
    }

    private func buildSubtreeSet(of rootID: String, from records: [LineRecord]) -> Set<String> {
        var result: Set<String> = [rootID]
        var queue = [rootID]
        while !queue.isEmpty {
            let parent = queue.removeFirst()
            let kids = records.filter { $0.parent == parent }.map(\.id)
            result.formUnion(kids)
            queue.append(contentsOf: kids)
        }
        return result
    }

    func moved(to url: URL, relativePath: String) {
        self.url = url
        self.relativePath = relativePath
    }

    // MARK: Lookup

    /// Lines on the primary branches, in document order.
    var activeNodes: [AMNode] {
        var result: [AMNode] = []
        root.forEach { if !$0.isRoot { result.append($0) } }
        return result
    }

    /// Every line, including inactive branches.
    var allNodes: [AMNode] {
        var result: [AMNode] = []
        root.forEach(includingAlternates: true) { if !$0.isRoot { result.append($0) } }
        return result
    }

    func node(withLineID lineID: String) -> AMNode? {
        allNodes.first { $0.lineID == lineID }
    }

    func node(withID id: UUID) -> AMNode? {
        allNodes.first { $0.id == id }
    }
}
