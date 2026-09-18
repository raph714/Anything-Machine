import CryptoKit
import Foundation
import Observation

enum NodeStatus: String, Codable, CaseIterable, Identifiable {
    case unimplemented
    case inProgress
    case implemented

    var id: String { rawValue }

    var label: String {
        switch self {
        case .unimplemented: "Unimplemented"
        case .inProgress: "In Progress"
        case .implemented: "Implemented"
        }
    }
}

/// One line of instructions. Children are the lines indented under it.
/// Alternates are the other branches that could stand in this node's place.
@Observable
final class AMNode: Identifiable {
    /// Lines longer than this should be split into children.
    static let maxLength = 160

    /// Identity for this editing session, for focus and drag and drop.
    let id = UUID()

    /// The line's permanent ID. It survives edits and relaunches, and it's how agents and the map refer to the line.
    var lineID: String

    var text: String {
        didSet {
            guard text != oldValue else { return }
            status = .unimplemented
            issue = nil
            isBug = false
            verification = nil
        }
    }

    var status: NodeStatus
    /// A problem reported for this line, usually a question for the author.
    var issue: String?
    /// True when the issue was reported by the author as a bug in the product's behavior.
    var isBug: Bool = false
    /// The last time an agent checked this line against the product.
    var verification: Verification?
    var children: [AMNode] = []
    var alternates: [AMNode] = []
    var isExpanded = true
    weak var parent: AMNode?

    /// Who created this branch and when, recorded when the person adds a branch.
    var createdBy: String?
    var createdAt: Date?

    init(text: String, status: NodeStatus = .unimplemented, lineID: String = AMNode.newLineID()) {
        self.text = text
        self.status = status
        self.lineID = lineID
    }

    static func newLineID() -> String {
        String(format: "%08x", UInt32.random(in: .min ... .max))
    }

    var isRoot: Bool { parent == nil }

    func addChild(_ child: AMNode, at index: Int? = nil) {
        child.parent = self
        for alternate in child.alternates { alternate.parent = self }
        if let index {
            children.insert(child, at: min(max(index, 0), children.count))
        } else {
            children.append(child)
        }
    }

    @discardableResult
    func removeFromParent() -> Int? {
        guard let parent, let index = parent.children.firstIndex(where: { $0 === self }) else { return nil }
        parent.children.remove(at: index)
        return index
    }

    var indexInParent: Int? {
        parent?.children.firstIndex { $0 === self }
    }

    /// Ancestor texts from the top-level line down to this one. The invisible file root is excluded.
    var path: [String] {
        var result: [String] = []
        var current: AMNode? = self
        while let node = current, !node.isRoot {
            result.append(node.text)
            current = node.parent
        }
        return result.reversed()
    }

    var depth: Int { path.count - 1 }

    /// Every node in this subtree, including inactive branches if asked, depth first.
    func forEach(includingAlternates: Bool = false, _ body: (AMNode) -> Void) {
        body(self)
        for child in children {
            child.forEach(includingAlternates: includingAlternates, body)
        }
        if includingAlternates {
            for alternate in alternates {
                alternate.forEach(includingAlternates: true, body)
            }
        }
    }

    // MARK: Version 2 identity

    /// How version 2 project files identified a line: a hash of its file and the text of it and its ancestors.
    static func legacyKey(filePath: String, path: [String]) -> String {
        let joined = ([filePath] + path).joined(separator: "\u{1F}")
        let digest = SHA256.hash(data: Data(joined.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
