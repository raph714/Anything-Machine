import AppKit
import SwiftUI

struct NodeRow: View {
    let node: AMNode
    let depth: Int
    let isFocused: Bool
    let focusRequest: FocusRequest?
    /// All node texts in the project, for [[link]] autocomplete.
    var allNodeTexts: [String] = []
    /// True when another node links to this one via [[...]]; renders the text in blue.
    var isLinked: Bool = false
    let perform: (NodeAction) -> Bool

    @State private var isHovering = false
    @State private var isDropTarget = false

    private static let levelColors: [Color] = [.blue, .purple, .teal, .orange, .pink, .green]
    private static let gutterBandWidth: CGFloat = 12
    private static let indentWidth: CGFloat = 12

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            gutter
            moveHandle

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    NodeTextField(
                        text: node.text,
                        placeholder: depth == 0 ? "What are you making?" : "Add detail",
                        focusRequest: focusRequest,
                        completionItems: allNodeTexts,
                        isLinked: isLinked,
                        onChange: { _ = perform(.textChanged($0)) },
                        onFocus: { _ = perform(.focused) },
                        onCommand: { command, caret in perform(.key(command, caret: caret)) },
                        onLinkClick: { linkText in
                            _ = perform(.navigateToLinkedNode(linkText))
                        }
                    )

                    if node.text.count > AMNode.maxLength {
                        Text("\(node.text.count)/\(AMNode.maxLength)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.orange)
                            .help("This line is long. Try splitting it into shorter lines indented under it.")
                    }

                    StatusDot(status: node.status, hasIssue: node.issue != nil, verification: node.verification)
                }

                if let issue = node.issue {
                    Label(issue, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
            .padding(.leading, 6 + CGFloat(depth) * Self.indentWidth)
            .padding(.trailing, 8)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(background)
        .overlay(alignment: .bottom) {
            if isDropTarget {
                Rectangle().fill(Color.accentColor).frame(height: 2)
            }
        }
        .onHover { isHovering = $0 }
        .dropDestination(for: String.self) { items, _ in
            guard let id = items.first.flatMap(UUID.init(uuidString:)) else { return false }
            return perform(.dropAfter(id))
        } isTargeted: {
            isDropTarget = $0
        }
    }

    private var background: some View {
        ZStack {
            Self.levelColors[depth % Self.levelColors.count].opacity(0.05)
            if isFocused {
                Color.accentColor.opacity(0.12)
            }
        }
    }

    private var gutter: some View {
        Button {
            _ = perform(.toggleExpanded)
        } label: {
            ZStack {
                Rectangle()
                    .fill(Self.levelColors[depth % Self.levelColors.count]
                        .opacity(node.children.isEmpty ? 0.15 : 0.55))
                if !node.children.isEmpty {
                    Image(systemName: node.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(.white.opacity(0.9))
                }
            }
            .frame(width: Self.gutterBandWidth)
        }
        .buttonStyle(.plain)
        .disabled(node.children.isEmpty)
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder
    private var moveHandle: some View {
        if isHovering || isFocused {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .frame(width: 20, alignment: .center)
                .padding(.top, 8)
                .draggable(node.id.uuidString)
                .help("Drag to move this line")
        } else {
            Color.clear.frame(width: 20)
        }
    }

}

struct StatusDot: View {
    let status: NodeStatus
    let hasIssue: Bool
    var verification: Verification?

    var body: some View {
        ZStack {
            if verified {
                Circle()
                    .fill(Color.green)
                    .frame(width: 11, height: 11)
                Image(systemName: "checkmark")
                    .font(.system(size: 6, weight: .heavy))
                    .foregroundStyle(.white)
            } else {
                Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)
            }
        }
        .frame(width: 14, height: 14)
        .contentShape(Rectangle())
        .help(helpText)
    }

    private var verified: Bool {
        status == .implemented && !hasIssue && verification?.result == .passed
    }

    private var color: Color {
        if hasIssue { return .red }
        switch status {
        case .unimplemented: return .gray.opacity(0.6)
        case .inProgress: return .orange
        case .implemented: return .green
        }
    }

    private var helpText: String {
        var text = hasIssue ? "\(status.label), with an issue" : status.label
        if let verification {
            let label = switch verification.result {
            case .passed: "Verified"
            case .failed: "Verification failed"
            }
            text += "\n\(label), \(verification.date.formatted(date: .abbreviated, time: .shortened))"
            if !verification.evidence.isEmpty {
                text += "\n\(verification.evidence)"
            }
        } else if status == .implemented {
            text += "\nNot verified yet"
        }
        return text
    }
}

struct BranchMenu: View {
    let node: AMNode
    let perform: (NodeAction) -> Bool

    var body: some View {
        Menu {
            Section("Branches") {
                Button {} label: {
                    Label(title(node), systemImage: "checkmark")
                }
                .disabled(true)
                ForEach(node.alternates) { alternate in
                    Button(title(alternate)) { _ = perform(.makePrimary(alternate)) }
                }
            }
            Divider()
            Menu("Prune") {
                ForEach(node.alternates) { alternate in
                    Button(title(alternate)) { _ = perform(.prune(alternate)) }
                }
            }
            Button("Keep Only This Branch") { _ = perform(.pruneOthers) }
        } label: {
            Label("\(node.alternates.count + 1)", systemImage: "arrow.triangle.branch")
                .labelStyle(.titleAndIcon)
                .font(.caption)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("\(node.alternates.count + 1) branches")
    }

    private func title(_ node: AMNode) -> String {
        let text = node.text.isEmpty ? "(empty)" : node.text
        let children = node.children.isEmpty ? "" : " (\(node.children.count) \(node.children.count == 1 ? "child" : "children"))"
        var meta = ""
        if let by = node.createdBy, let at = node.createdAt {
            meta = " — \(by), \(at.formatted(date: .abbreviated, time: .omitted))"
        } else if let at = node.createdAt {
            meta = " — \(at.formatted(date: .abbreviated, time: .omitted))"
        }
        return text + children + meta
    }
}
