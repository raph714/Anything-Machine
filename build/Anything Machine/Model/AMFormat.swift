import Foundation

/// Reads and writes `.am` files: one node per line, children indented with tabs.
enum AMFormat {
    static let fileExtension = "am"
    static let spacesPerLevel = 4

    /// Parses text into nodes under a new invisible root.
    static func parse(_ text: String) -> AMNode {
        let root = AMNode(text: "")
        var stack: [(level: Int, node: AMNode)] = []

        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            var level = indentLevel(of: rawLine)
            let maxLevel = (stack.last?.level ?? -1) + 1
            level = min(level, maxLevel)

            while let last = stack.last, last.level >= level {
                stack.removeLast()
            }

            let node = AMNode(text: trimmed)
            (stack.last?.node ?? root).addChild(node)
            stack.append((level, node))
        }
        return root
    }

    static func serialize(_ root: AMNode) -> String {
        var lines: [String] = []
        for child in root.children {
            append(child, level: 0, to: &lines)
        }
        return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    /// Serializes a single node and its children, starting at level zero.
    static func serialize(subtree node: AMNode) -> String {
        var lines: [String] = []
        append(node, level: 0, to: &lines)
        return lines.joined(separator: "\n")
    }

    private static func append(_ node: AMNode, level: Int, to lines: inout [String]) {
        lines.append(String(repeating: "\t", count: level) + node.text)
        for child in node.children {
            append(child, level: level + 1, to: &lines)
        }
    }

    private static func indentLevel(of line: String) -> Int {
        var tabs = 0
        var spaces = 0
        for character in line {
            if character == "\t" {
                tabs += 1
            } else if character == " " {
                spaces += 1
            } else {
                break
            }
        }
        return tabs + spaces / spacesPerLevel
    }
}
