import Foundation
import Observation

enum Caret: Equatable {
    case start
    case end
    case offset(Int)
}

struct FocusRequest: Equatable {
    let nodeID: UUID
    let caret: Caret
    let serial: Int
}

struct VisibleRow: Identifiable {
    let node: AMNode
    let depth: Int
    var id: UUID { node.id }
}

/// Focus and structural editing for the tree editor.
@Observable
final class EditorState {
    var focusedNodeID: UUID?
    private(set) var focusRequest: FocusRequest?
    private var serial = 0
    /// When set, the tree editor shows this node's subtree instead of the full file. Cleared when the file changes.
    var rootNodeID: UUID?

    /// The window's undo manager, handed over by the editor view.
    @ObservationIgnored weak var undoManager: UndoManager?
    /// The line last typed in and when, so a burst of typing becomes one undo step.
    @ObservationIgnored var lastTextEdit: (lineID: String, date: Date)?

    /// True when typing continues in the same line without a pause, so it joins the current undo step.
    func continuesTyping(in node: AMNode) -> Bool {
        let now = Date()
        defer { lastTextEdit = (node.lineID, now) }
        guard let last = lastTextEdit else { return false }
        return last.lineID == node.lineID && now.timeIntervalSince(last.date) < 2
    }

    func focus(_ node: AMNode, caret: Caret = .end) {
        serial += 1
        focusedNodeID = node.id
        focusRequest = FocusRequest(nodeID: node.id, caret: caret, serial: serial)
    }

    // MARK: Visibility

    static func visibleRows(of root: AMNode) -> [VisibleRow] {
        var rows: [VisibleRow] = []
        func walk(_ node: AMNode, depth: Int) {
            rows.append(VisibleRow(node: node, depth: depth))
            guard node.isExpanded else { return }
            for child in node.children { walk(child, depth: depth + 1) }
        }
        for child in root.children { walk(child, depth: 0) }
        return rows
    }

    static func maxDepth(of root: AMNode) -> Int {
        func depth(_ node: AMNode) -> Int {
            node.children.map { depth($0) + 1 }.max() ?? 0
        }
        return root.children.map { depth($0) }.max() ?? 0
    }

    /// Expands lines above `depth` and collapses the rest. Depth 0 shows only top-level lines.
    static func setDepth(_ depth: Int, in root: AMNode) {
        func walk(_ node: AMNode, level: Int) {
            node.isExpanded = level < depth
            for child in node.children { walk(child, level: level + 1) }
        }
        for child in root.children { walk(child, level: 0) }
    }

    /// The deepest level currently revealed everywhere, for the depth control.
    static func currentDepth(of root: AMNode) -> Int {
        func walk(_ node: AMNode, level: Int) -> Int {
            guard !node.children.isEmpty else { return Int.max }
            guard node.isExpanded else { return level }
            return node.children.map { walk($0, level: level + 1) }.min() ?? Int.max
        }
        let value = root.children.map { walk($0, level: 0) }.min() ?? 0
        return value == Int.max ? maxDepth(of: root) : value
    }

    static func expandAll(_ node: AMNode) {
        node.forEach { $0.isExpanded = true }
    }

    // MARK: Structure

    /// Handles Return. Returns the node that should take focus and where the caret goes.
    static func insertLine(at node: AMNode, caretOffset: Int) -> (AMNode, Caret) {
        guard let parent = node.parent, let index = node.indexInParent else { return (node, .end) }
        let offset = min(max(caretOffset, 0), node.text.count)

        if offset == 0 && !node.text.isEmpty {
            parent.addChild(AMNode(text: ""), at: index)
            return (node, .start)
        }

        let splitIndex = node.text.index(node.text.startIndex, offsetBy: offset)
        let tail = String(node.text[splitIndex...]).trimmingCharacters(in: .whitespaces)
        if offset < node.text.count {
            node.text = String(node.text[..<splitIndex]).trimmingCharacters(in: .whitespaces)
        }

        // Always a sibling, never a child, so Return never changes a line's level.
        let newNode = AMNode(text: tail)
        parent.addChild(newNode, at: index + 1)
        return (newNode, .start)
    }

    static func addFirstLine(to root: AMNode) -> AMNode {
        let node = AMNode(text: "")
        root.addChild(node)
        return node
    }

    static func indent(_ node: AMNode) {
        guard let parent = node.parent, let index = node.indexInParent, index > 0 else { return }
        let newParent = parent.children[index - 1]
        node.removeFromParent()
        newParent.addChild(node)
        newParent.isExpanded = true
    }

    static func outdent(_ node: AMNode) {
        guard let parent = node.parent, let grandparent = parent.parent, let parentIndex = parent.indexInParent else { return }
        node.removeFromParent()
        grandparent.addChild(node, at: parentIndex + 1)
    }

    static func move(_ node: AMNode, by delta: Int) {
        guard let parent = node.parent, let index = node.indexInParent else { return }
        let target = index + delta
        guard parent.children.indices.contains(target) else { return }
        parent.children.swapAt(index, target)
    }

    /// Moves `node` so it sits right after `target`, as its sibling.
    static func move(_ node: AMNode, after target: AMNode) {
        guard node !== target, !isAncestor(node, of: target), target.parent != nil else { return }
        node.removeFromParent()
        guard let targetParent = target.parent, let targetIndex = target.indexInParent else { return }
        targetParent.addChild(node, at: targetIndex + 1)
    }

    static func isAncestor(_ candidate: AMNode, of node: AMNode) -> Bool {
        var current = node.parent
        while let ancestor = current {
            if ancestor === candidate { return true }
            current = ancestor.parent
        }
        return false
    }

    /// Removes a line and its children. Returns the line that should take focus.
    static func delete(_ node: AMNode, rows: [VisibleRow]) -> AMNode? {
        let rowIndex = rows.firstIndex { $0.node === node }
        // The map still knows the removed lines' code, so the next build removes it. The parent's meaning didn't change.
        node.removeFromParent()
        guard let rowIndex else { return nil }
        let previous = rows[..<rowIndex].last { !isAncestor(node, of: $0.node) }
        let next = rows[(rowIndex + 1)...].first { !isAncestor(node, of: $0.node) }
        return previous?.node ?? next?.node
    }

    // MARK: Branches

    /// Adds a new branch next to `node` and makes it primary. Returns the new branch.
    static func addBranch(to node: AMNode) -> AMNode? {
        guard let parent = node.parent, let index = node.indexInParent else { return nil }
        let branch = AMNode(text: node.text)
        branch.parent = parent
        branch.alternates = node.alternates + [node]
        node.alternates = []
        parent.children[index] = branch
        return branch
    }

    static func makePrimary(_ alternate: AMNode, replacing slot: AMNode) {
        guard let parent = slot.parent, let index = slot.indexInParent else { return }
        alternate.parent = parent
        alternate.alternates = slot.alternates.filter { $0 !== alternate } + [slot]
        slot.alternates = []
        parent.children[index] = alternate
    }

    static func prune(_ alternate: AMNode, from slot: AMNode) {
        slot.alternates.removeAll { $0 === alternate }
    }

    static func pruneOthers(keeping slot: AMNode) {
        slot.alternates = []
    }
}
