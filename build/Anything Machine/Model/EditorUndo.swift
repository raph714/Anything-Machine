import Foundation

/// A file's lines at one moment, for undo and redo.
struct FileSnapshot {
    let records: [LineRecord]
    let collapsedLineIDs: Set<String>
    let focusedLineID: String?
    /// True for status changes, whose undo has to bring the old status back.
    /// Other undos keep statuses as they are now, so undoing an edit can't hide what a build did since.
    let includesStatus: Bool
}

extension InstructionFile {
    func undoSnapshot(focusedLineID: String?, includesStatus: Bool) -> FileSnapshot {
        FileSnapshot(
            records: currentState().lines,
            collapsedLineIDs: Set(allNodes.filter { !$0.isExpanded }.map(\.lineID)),
            focusedLineID: focusedLineID,
            includesStatus: includesStatus
        )
    }
}

extension Project {
    /// Registers an undo step that puts a file back the way it was in `snapshot`.
    func registerUndo(restoring snapshot: FileSnapshot, in file: InstructionFile, actionName: String) {
        guard let undoManager = editor.undoManager else { return }
        undoManager.registerUndo(withTarget: self) { project in
            project.restore(snapshot, in: file, actionName: actionName)
        }
        undoManager.setActionName(actionName)
    }

    /// Makes a change that isn't a node action undoable, such as adding a file's first line.
    func performUndoable(in file: InstructionFile, actionName: String, includesStatus: Bool = false, _ change: () -> Void) {
        editor.lastTextEdit = nil
        let focusedLineID = editor.focusedNodeID.flatMap { file.node(withID: $0)?.lineID }
        let before = file.undoSnapshot(focusedLineID: focusedLineID, includesStatus: includesStatus)
        change()
        if before.records != file.currentState().lines {
            registerUndo(restoring: before, in: file, actionName: actionName)
        }
    }

    /// Undo steps can't survive the files changing underneath them, such as a reload from disk or an import.
    func clearUndoHistory() {
        editor.lastTextEdit = nil
        editor.undoManager?.removeAllActions(withTarget: self)
    }

    private func restore(_ snapshot: FileSnapshot, in file: InstructionFile, actionName: String) {
        guard files.contains(where: { $0 === file }) else { return }
        editor.lastTextEdit = nil

        // Registering the current state while undoing puts it on the redo stack, and the reverse while redoing.
        let focusedNow = editor.focusedNodeID.flatMap { file.node(withID: $0)?.lineID }
        let current = file.undoSnapshot(focusedLineID: focusedNow, includesStatus: snapshot.includesStatus)
        registerUndo(restoring: current, in: file, actionName: actionName)

        let records = snapshot.includesStatus
            ? snapshot.records
            : carryOverStatuses(into: snapshot.records, from: current.records, in: file)
        file.replaceTree(with: records, collapsedLineIDs: snapshot.collapsedLineIDs)

        selectedURL = file.url
        if let lineID = snapshot.focusedLineID ?? focusedNow, let node = file.node(withLineID: lineID) {
            editor.focus(node)
        } else {
            editor.focusedNodeID = nil
        }
        didEdit()
    }

    /// A restored line keeps its current status when its text is the same as now. When its code was built for
    /// different text, it needs building again. Otherwise it gets the status it had when the snapshot was taken.
    private func carryOverStatuses(into records: [LineRecord], from current: [LineRecord], in file: InstructionFile) -> [LineRecord] {
        let currentByID = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return records.map { record in
            var record = record
            if let now = currentByID[record.id], now.text == record.text {
                record.status = now.status
                record.issue = now.issue
                record.isBug = now.isBug
                record.verification = now.verification
            } else if let builtText = map.entry(for: record.id, in: file.relativePath)?.builtText, builtText != record.text {
                record.status = .unimplemented
                record.issue = nil
                record.isBug = nil
                record.verification = nil
            }
            return record
        }
    }
}
