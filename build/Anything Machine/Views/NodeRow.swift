import AppKit
import SwiftUI

struct NodeRow: View {
    let node: AMNode
    let depth: Int
    let isFocused: Bool
    let focusRequest: FocusRequest?
    /// Where this line's code lives, from the map.
    let code: [CodeLocation]
    /// All node texts in the project, for [[link]] autocomplete.
    var allNodeTexts: [String] = []
    /// Called when the user command-clicks a [[link]]. Returns a Bool for discardable chaining.
    var onLinkClick: ((String) -> Void)?
    let perform: (NodeAction) -> Bool

    @State private var isHovering = false
    @State private var isDropTarget = false

    private static let levelColors: [Color] = [.blue, .purple, .teal, .orange, .pink, .green]

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            moveHandle

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    disclosure

                    NodeTextField(
                        text: node.text,
                        placeholder: depth == 0 ? "What are you making?" : "Add detail",
                        focusRequest: focusRequest,
                        completionItems: allNodeTexts,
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

                    if !node.alternates.isEmpty {
                        BranchMenu(node: node, perform: perform)
                    }

                    StatusDot(status: node.status, hasIssue: node.issue != nil, verification: node.verification)

                    NodeMenu(node: node, code: code, perform: perform)
                        .opacity(isHovering || isFocused ? 1 : 0)
                }

                if let issue = node.issue {
                    Label(issue, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .padding(.leading, 36)
                }

                if isHovering || isFocused || node.issue != nil {
                    HStack(spacing: 8) {
                        Button("Build") { _ = perform(.build) }
                            .help(buildCount == 1
                                ? "Have the agent build this line"
                                : "Have the agent build the \(buildCount) lines here that still need building")
                        Button(node.issue == nil ? "Verify" : "Verify Again") { _ = perform(.verify) }
                            .help("Check this line against the product")
                        Button("Add Child") { _ = perform(.addChild) }
                            .help("Add a child line to refine this one")
                        Button("Add Branch") { _ = perform(.addBranch) }
                            .help("Add an alternate version of this line")
                        if !node.alternates.isEmpty {
                            BranchMenu(node: node, perform: perform)
                        }
                        Picker("Status", selection: Binding(get: { node.status }, set: { _ = perform(.setStatus($0)) })) {
                            ForEach(NodeStatus.allCases) { status in
                                Text(status.label).tag(status)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                        Button("Navigate To") { _ = perform(.navigateTo) }
                            .help("View this line as the root of the tree")
                        Button("Expand with AI") { _ = perform(.expandWithAI) }
                            .help("Break this line down into sub-processes using AI")
                        if node.issue != nil {
                            Button("Mark as Verified") { _ = perform(.markVerified) }
                                .help("Vouch for this line yourself, when the check was wrong")
                            Button("Dismiss") { _ = perform(.dismissIssue) }
                                .help("Clear this problem and leave the line as it is")
                        }
                    }
                    .controlSize(.small)
                    .padding(.leading, 36)
                }
            }
            .padding(.leading, CGFloat(depth) * 22 + 8)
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

    /// How many lines a Build here would send: those in this line's subtree that aren't implemented yet.
    private var buildCount: Int {
        var count = 0
        node.forEach { if !$0.text.isEmpty && $0.status != .implemented { count += 1 } }
        return max(count, 1)
    }

    private var background: some View {
        ZStack {
            Self.levelColors[depth % Self.levelColors.count].opacity(0.05)
            if isFocused {
                Color.accentColor.opacity(0.12)
            }
        }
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

    @ViewBuilder
    private var disclosure: some View {
        if node.children.isEmpty {
            Color.clear.frame(width: 14, height: 14)
        } else {
            Button {
                _ = perform(NSEvent.modifierFlags.contains(.option) ? .expandAll : .toggleExpanded)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .rotationEffect(.degrees(node.isExpanded ? 90 : 0))
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(node.isExpanded ? "Hide children (Option-click to show all)" : "Show children (Option-click to show all)")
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

private struct BranchMenu: View {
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

private struct NodeMenu: View {
    let node: AMNode
    let code: [CodeLocation]
    let perform: (NodeAction) -> Bool

    var body: some View {
        Menu {
            Picker("Status", selection: Binding(get: { node.status }, set: { _ = perform(.setStatus($0)) })) {
                ForEach(NodeStatus.allCases) { status in
                    Text(status.label).tag(status)
                }
            }
            Divider()
            Button("Add Child") { _ = perform(.addChild) }
            Button("Add Branch") { _ = perform(.addBranch) }
            if !node.children.isEmpty {
                Button("Show All Children") { _ = perform(.expandAll) }
            }
            Divider()
            Button("Build This Line") { _ = perform(.build) }
                .disabled(node.text.isEmpty)
            Button("Verify This Line") { _ = perform(.verify) }
                .disabled(node.text.isEmpty)
            if node.issue != nil || node.verification?.result != .passed {
                Button("Mark as Verified") { _ = perform(.markVerified) }
            }
            if node.issue != nil {
                Button("Dismiss Problem") { _ = perform(.dismissIssue) }
            }
            if !code.isEmpty {
                Menu("Code") {
                    ForEach(code, id: \.self) { location in
                        Button(location.summary) { _ = perform(.openCode(location)) }
                    }
                }
            }
            Divider()
            Button("Navigate to This Line") { _ = perform(.navigateTo) }
            Divider()
            Button("Delete Line", role: .destructive) { _ = perform(.delete) }
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 18, height: 14)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}
