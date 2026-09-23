import AppKit

enum EditorKeyCommand {
    case newLine
    case indent
    case outdent
    case focusPrevious
    case focusNext
    case mergeWithPrevious
    case escape
}

enum NodeAction {
    case textChanged(String)
    case focused
    case key(EditorKeyCommand, caret: Int)
    case toggleExpanded
    case expandAll
    case setStatus(NodeStatus)
    case addChild
    case addBranch
    case makePrimary(AMNode)
    case prune(AMNode)
    case pruneOthers
    case moveUp
    case moveDown
    case delete
    /// Moves the dragged line, identified by its session ID, to sit after this one.
    case dropAfter(UUID)
    case build
    case verify
    /// A person vouches for the line themselves, when verification was wrong or only they can confirm it.
    case markVerified
    /// Clears a problem without changing anything else.
    case dismissIssue
    /// Records the author's description of wrong behavior as the node's problem, and marks it as a bug.
    case reportBug(String)
    /// Shows a product file the map links to this line.
    case openCode(CodeLocation)
    /// Uses this node as the root of the tree view, showing only its subtree.
    case navigateTo
    /// Asks the AI to break this node down into child sub-processes.
    case expandWithAI
    /// Navigates to the node whose text matches the given link text, across all files.
    case navigateToLinkedNode(String)
}

extension Project {
    /// Applies an editing action to a line, with undo support. Returns false when the action didn't apply,
    /// so a key press can fall through to the text field.
    @discardableResult
    func perform(_ action: NodeAction, on node: AMNode, in file: InstructionFile) -> Bool {
        guard let undoable = Self.undoable(action) else {
            if case .focused = action { editor.lastTextEdit = nil }
            return apply(action, on: node, in: file)
        }

        let joinsTyping: Bool
        if case .textChanged = action {
            joinsTyping = editor.continuesTyping(in: node)
        } else {
            editor.lastTextEdit = nil
            joinsTyping = false
        }

        let before = joinsTyping ? nil : file.undoSnapshot(focusedLineID: node.lineID, includesStatus: undoable.includesStatus)
        let applied = apply(action, on: node, in: file)
        if applied, let before, before.records != file.currentState().lines {
            registerUndo(restoring: before, in: file, actionName: undoable.name)
        }
        return applied
    }

    /// The undo menu name for actions that change the tree, and whether undoing them restores statuses.
    private static func undoable(_ action: NodeAction) -> (name: String, includesStatus: Bool)? {
        switch action {
        case .textChanged: ("Typing", false)
        case .key(let command, _):
            switch command {
            case .newLine: ("New Line", false)
            case .indent: ("Indent", false)
            case .outdent: ("Outdent", false)
            case .mergeWithPrevious: ("Join Lines", false)
            case .focusPrevious, .focusNext, .escape: nil
            }
        case .setStatus: ("Change Status", true)
        case .addChild: ("Add Child", false)
        case .addBranch: ("Add Branch", false)
        case .makePrimary: ("Switch Branch", false)
        case .prune: ("Prune Branch", false)
        case .pruneOthers: ("Keep Only This Branch", false)
        case .moveUp, .moveDown, .dropAfter: ("Move Line", false)
        case .delete: ("Delete Line", false)
        case .markVerified: ("Mark as Verified", true)
        case .dismissIssue: ("Dismiss Problem", true)
        case .reportBug: ("Report Bug", true)
        case .focused, .toggleExpanded, .expandAll, .build, .verify, .openCode, .navigateTo, .expandWithAI, .navigateToLinkedNode: nil
        }
    }

    private func apply(_ action: NodeAction, on node: AMNode, in file: InstructionFile) -> Bool {
        let rows = EditorState.visibleRows(of: file.root)

        switch action {
        case .textChanged(let text):
            guard node.text != text else { return true }
            let oldText = node.text
            node.text = text
            // Keep [[references]] pointing at this node when its text changes.
            // Updating the reference text in another node doesn't change what that node does,
            // so we preserve its implementation status rather than marking it unimplemented.
            if !oldText.isEmpty, !text.isEmpty {
                let oldRef = "[[\(oldText)]]"
                let newRef = "[[\(text)]]"
                for file in files {
                    file.root.forEach { other in
                        if other !== node, other.text.contains(oldRef) {
                            let savedStatus = other.status
                            let savedIssue = other.issue
                            let savedIsBug = other.isBug
                            let savedVerification = other.verification
                            other.text = other.text.replacingOccurrences(of: oldRef, with: newRef)
                            other.status = savedStatus
                            other.issue = savedIssue
                            other.isBug = savedIsBug
                            other.verification = savedVerification
                        }
                    }
                }
            }
        case .focused:
            editor.focusedNodeID = node.id
            return true
        case .key(let command, let caret):
            return handleKey(command, caret: caret, node: node, rows: rows)
        case .toggleExpanded:
            node.isExpanded.toggle()
            return true
        case .expandAll:
            EditorState.expandAll(node)
            return true
        case .setStatus(let status):
            node.status = status
            if status == .implemented { node.issue = nil; node.isBug = false }
        case .addChild:
            let child = AMNode(text: "")
            node.addChild(child)
            node.isExpanded = true
            editor.focus(child)
        case .addBranch:
            guard let branch = EditorState.addBranch(to: node) else { return false }
            branch.createdBy = NSFullUserName()
            branch.createdAt = Date()
            editor.focus(branch)
        case .makePrimary(let alternate):
            EditorState.makePrimary(alternate, replacing: node)
            editor.focus(alternate)
        case .prune(let alternate):
            EditorState.prune(alternate, from: node)
        case .pruneOthers:
            EditorState.pruneOthers(keeping: node)
        case .moveUp:
            EditorState.move(node, by: -1)
            editor.focus(node)
        case .moveDown:
            EditorState.move(node, by: 1)
            editor.focus(node)
        case .delete:
            if let next = EditorState.delete(node, rows: rows) {
                editor.focus(next)
            } else {
                editor.focusedNodeID = nil
            }
        case .dropAfter(let id):
            guard let dragged = file.node(withID: id), dragged !== node else { return false }
            EditorState.move(dragged, after: node)
        case .build:
            // A line's children refine it, so building it builds the ones under it that still need it.
            let lines = linesToBuild(from: node, in: file)
            guard !build.isBusy, !lines.isEmpty else { return false }
            build.build(lines)
            return true
        case .verify:
            guard !build.isBusy, !node.text.isEmpty else { return false }
            build.verify([(file: file, node: node)])
            return true
        case .markVerified:
            node.status = .implemented
            node.issue = nil
            node.isBug = false
            node.verification = Verification(result: .passed, evidence: "Manually verified.", date: Date())
        case .dismissIssue:
            guard node.issue != nil else { return false }
            node.issue = nil
            node.isBug = false
        case .reportBug(let description):
            node.status = .unimplemented
            node.issue = description
            node.isBug = true
            node.verification = nil
        case .openCode(let location):
            selectedURL = buildURL.appending(path: location.file)
            return true
        case .navigateTo:
            editor.rootNodeID = node.id
            return true
        case .navigateToLinkedNode(let linkText):
            guard let line = locate(nodeWithText: linkText) else { return false }
            selectedURL = line.file.url
            editor.rootNodeID = nil
            editor.focus(line.node)
            return true
        case .expandWithAI:
            guard !build.isBusy, !node.text.isEmpty else { return false }
            build.expandWithAI((file: file, node: node))
            return true
        }

        didEdit()
        return true
    }

    private func handleKey(_ command: EditorKeyCommand, caret: Int, node: AMNode, rows: [VisibleRow]) -> Bool {
        let index = rows.firstIndex { $0.node === node }

        switch command {
        case .newLine:
            let (target, targetCaret) = EditorState.insertLine(at: node, caretOffset: caret)
            editor.focus(target, caret: targetCaret)
        case .indent:
            EditorState.indent(node)
            editor.focus(node, caret: .offset(caret))
        case .outdent:
            guard let parent = node.parent, !parent.isRoot else { return true }
            // Outdenting always reaches the same level as the parent — merge into parent instead.
            if !node.alternates.isEmpty {
                let alert = NSAlert()
                alert.messageText = "Prune branches first"
                alert.informativeText = "This node has branches. Prune to one branch before merging it into the parent."
                alert.runModal()
                return true
            }
            let tail = node.text
            let joinOffset = parent.text.count
            let separator = parent.text.isEmpty ? "" : " "
            let childrenToReparent = node.children
            node.removeFromParent()
            parent.text += separator + tail
            for child in childrenToReparent {
                parent.addChild(child)
            }
            editor.focus(parent, caret: .offset(joinOffset + separator.count))
        case .focusPrevious:
            if let index, index > 0 {
                editor.focus(rows[index - 1].node, caret: .offset(caret))
            }
            return true
        case .focusNext:
            if let index, index + 1 < rows.count {
                editor.focus(rows[index + 1].node, caret: .offset(caret))
            }
            return true
        case .mergeWithPrevious:
            if node.depth > 0 {
                EditorState.outdent(node)
                editor.focus(node, caret: .start)
                break
            }
            guard node.children.isEmpty, node.alternates.isEmpty, let index, index > 0 else { return false }
            let previous = rows[index - 1].node
            let offset = previous.text.count
            let text = node.text
            node.removeFromParent()
            previous.text += text
            editor.focus(previous, caret: .offset(offset))
        case .escape:
            NSApp.keyWindow?.makeFirstResponder(nil)
            editor.focusedNodeID = nil
            return true
        }

        didEdit()
        return true
    }

    // MARK: Menu commands

    var focusedNode: InstructionLine? {
        guard let id = editor.focusedNodeID,
              let file = selectedFile,
              let node = file.node(withID: id),
              node.indexInParent != nil
        else { return nil }
        return (file, node)
    }

    func performOnFocusedNode(_ action: NodeAction) {
        guard let focused = focusedNode else {
            NSSound.beep()
            return
        }
        perform(action, on: focused.node, in: focused.file)
    }
}
