import AppKit

enum NodeAction {
    case textChanged(String)
    case focused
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
    case build
    case verify
    /// A person vouches for the line themselves, when verification was wrong or only they can confirm it.
    case markVerified
    /// Accepts the spec written for this line, so the next build can use it.
    case approveSpec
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
    @discardableResult
    func perform(_ action: NodeAction, on node: AMNode, in file: InstructionFile) -> Bool {
        return apply(action, on: node, in: file)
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
        case .toggleExpanded:
            node.isExpanded.toggle()
            return true
        case .expandAll:
            EditorState.expandAll(node)
            return true
        case .setStatus(let status):
            performUndoable(in: file, actionName: "Set Status", includesStatus: true) {
                node.status = status
                if status == .implemented { node.issue = nil; node.isBug = false }
            }
            didEdit()
            return true
        case .addChild:
            performUndoable(in: file, actionName: "Add Child") {
                let child = AMNode(text: "")
                node.addChild(child)
                node.isExpanded = true
                editor.focus(child)
            }
            didEdit()
            return true
        case .addBranch:
            performUndoable(in: file, actionName: "Add Branch") {
                guard let branch = EditorState.addBranch(to: node) else { return }
                branch.createdBy = NSFullUserName()
                branch.createdAt = Date()
                editor.focus(branch)
            }
            didEdit()
            return true
        case .makePrimary(let alternate):
            performUndoable(in: file, actionName: "Switch Branch") {
                EditorState.makePrimary(alternate, replacing: node)
                editor.focus(alternate)
            }
            didEdit()
            return true
        case .prune(let alternate):
            performUndoable(in: file, actionName: "Prune Branch") {
                EditorState.prune(alternate, from: node)
            }
            didEdit()
            return true
        case .pruneOthers:
            performUndoable(in: file, actionName: "Keep Only This Branch") {
                EditorState.pruneOthers(keeping: node)
            }
            didEdit()
            return true
        case .moveUp:
            performUndoable(in: file, actionName: "Move Up") {
                EditorState.move(node, by: -1)
                editor.focus(node)
            }
            didEdit()
            return true
        case .moveDown:
            performUndoable(in: file, actionName: "Move Down") {
                EditorState.move(node, by: 1)
                editor.focus(node)
            }
            didEdit()
            return true
        case .delete:
            performUndoable(in: file, actionName: "Delete Line") {
                if let next = EditorState.delete(node, rows: rows) {
                    editor.focus(next)
                } else {
                    editor.focusedNodeID = nil
                }
            }
            didEdit()
            return true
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
        case .approveSpec:
            approveSpecs([(file: file, node: node)])
            return true
        case .markVerified:
            performUndoable(in: file, actionName: "Mark Verified", includesStatus: true) {
                node.status = .implemented
                node.issue = nil
                node.isBug = false
                node.verification = Verification(result: .passed, evidence: "Manually verified.", date: Date())
            }
            didEdit()
            return true
        case .dismissIssue:
            guard node.issue != nil else { return false }
            performUndoable(in: file, actionName: "Dismiss Problem", includesStatus: true) {
                node.issue = nil
                node.isBug = false
            }
            didEdit()
            return true
        case .reportBug(let description):
            performUndoable(in: file, actionName: "Report Bug", includesStatus: true) {
                node.status = .unimplemented
                node.issue = description
                node.isBug = true
                node.verification = nil
            }
            didEdit()
            return true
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
