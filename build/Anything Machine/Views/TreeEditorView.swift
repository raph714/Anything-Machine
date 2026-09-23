import AppKit
import SwiftUI

struct TreeEditorView: View {
    let file: InstructionFile
    let project: Project
    @Environment(\.undoManager) private var undoManager

    private var displayRoot: AMNode {
        if let id = project.editor.rootNodeID, let node = file.node(withID: id) {
            return node
        }
        return file.root
    }

    var body: some View {
        let root = displayRoot
        let rows = EditorState.visibleRows(of: root)
        VStack(spacing: 0) {
            header
            if !root.isRoot {
                subtreeNav(for: root)
            }
            Divider()
            if root.isRoot && root.children.isEmpty {
                ContentUnavailableView {
                    Label("Empty File", systemImage: "text.alignleft")
                } description: {
                    Text("Each line is one instruction. Indent a line with Tab to add detail to the line above it.")
                } actions: {
                    Button("Add First Line") {
                        project.performUndoable(in: file, actionName: "Add Line") {
                            let node = EditorState.addFirstLine(to: file.root)
                            project.editor.focus(node)
                        }
                        project.didEdit()
                    }
                }
            } else {
                lines(rows)
            }
        }
        .onAppear { project.editor.undoManager = undoManager }
        .onChange(of: file.id) { project.editor.rootNodeID = nil }
    }

    private var allNodeTexts: [String] {
        var texts: [String] = []
        for f in project.files {
            f.root.forEach { node in if !node.text.isEmpty { texts.append(node.text) } }
        }
        return texts
    }

    /// Texts of nodes that are referenced via [[...]] somewhere in the project.
    private var linkedNodeTexts: Set<String> {
        var result = Set<String>()
        guard let regex = try? NSRegularExpression(pattern: #"\[\[([^\]]+)\]\]"#) else { return result }
        for f in project.files {
            f.root.forEach { node in
                let range = NSRange(node.text.startIndex..., in: node.text)
                regex.enumerateMatches(in: node.text, range: range) { match, _, _ in
                    guard let match, let r = Range(match.range(at: 1), in: node.text) else { return }
                    result.insert(String(node.text[r]))
                }
            }
        }
        return result
    }

    private func lines(_ rows: [VisibleRow]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                let linked = linkedNodeTexts
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        NodeRow(
                            node: row.node,
                            depth: row.depth,
                            isFocused: project.editor.focusedNodeID == row.node.id,
                            focusRequest: project.editor.focusRequest?.nodeID == row.node.id ? project.editor.focusRequest : nil,
                            allNodeTexts: allNodeTexts,
                            isLinked: linked.contains(row.node.text)
                        ) { action in
                            project.perform(action, on: row.node, in: file)
                        }
                        .id(row.node.id)
                    }
                }
                .padding(.vertical, 8)
            }
            .onChange(of: project.editor.focusRequest) { _, request in
                if let request {
                    proxy.scrollTo(request.nodeID)
                }
            }
        }
    }

    @ViewBuilder
    private func subtreeNav(for node: AMNode) -> some View {
        let parent = node.parent
        HStack(spacing: 6) {
            Button {
                if let parent, !parent.isRoot {
                    project.editor.rootNodeID = parent.id
                } else {
                    project.editor.rootNodeID = nil
                }
            } label: {
                Label(parent?.isRoot == true || parent == nil ? file.relativePath : (parent?.text ?? "Up"), systemImage: "chevron.left")
                    .font(.callout)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            Text(node.text.isEmpty ? "(empty)" : node.text)
                .font(.callout)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var header: some View {
        let maxDepth = EditorState.maxDepth(of: file.root)
        let depth = EditorState.currentDepth(of: file.root)
        let nodes = file.activeNodes
        let remaining = nodes.filter { $0.status != .implemented }.count
        let removed = project.removedLines.filter { $0.instructionPath == file.relativePath }.count

        return HStack(spacing: 12) {
            Text(file.relativePath)
                .font(.headline)
            Text(remaining == 0 ? "\(nodes.count) lines, all implemented" : "\(nodes.count) lines, \(remaining) to build")
                .font(.callout)
                .foregroundStyle(.secondary)
            if removed > 0 {
                Text("\(removed) removed \(removed == 1 ? "line" : "lines") to clean up")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .help("These lines still have code in the product. The next build removes it.")
            }
            Spacer()
            HStack(spacing: 4) {
                Text("Depth")
                    .foregroundStyle(.secondary)
                Button {
                    EditorState.setDepth(max(depth - 1, 0), in: file.root)
                } label: {
                    Image(systemName: "minus")
                }
                .disabled(depth == 0)
                Text(depth >= maxDepth ? "All" : "\(depth)")
                    .monospacedDigit()
                    .frame(minWidth: 26)
                Button {
                    EditorState.setDepth(depth + 1, in: file.root)
                } label: {
                    Image(systemName: "plus")
                }
                .disabled(depth >= maxDepth)
                Button("All") {
                    EditorState.setDepth(maxDepth, in: file.root)
                }
                .disabled(depth >= maxDepth)
            }
            .controlSize(.small)
            .help("How many levels of lines to show")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
