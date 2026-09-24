import AppKit
import SwiftUI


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
