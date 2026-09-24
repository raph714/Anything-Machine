import AppKit
import SwiftUI

/// Shows controls for the selected node, or a prompt to select one.
struct InspectorView: View {
    let project: Project

    var body: some View {
        if let line = project.focusedNode {
            NodeInspector(project: project, file: line.file, node: line.node)
        } else {
            ContentUnavailableView {
                Label("No Node Selected", systemImage: "cursorarrow")
            } description: {
                Text("Select a node to see its controls.")
            }
        }
    }
}

private struct NodeInspector: View {
    let project: Project
    let file: InstructionFile
    let node: AMNode

    private var spec: LineSpec? {
        project.spec.entry(for: node.lineID, in: file.relativePath)
    }

    private var code: [CodeLocation] {
        project.map.entry(for: node.lineID, in: file.relativePath)?.code ?? []
    }

    private func perform(_ action: NodeAction) {
        _ = project.perform(action, on: node, in: file)
    }

    private var buildCount: Int {
        var count = 0
        node.forEach { if !$0.text.isEmpty && $0.status != .implemented { count += 1 } }
        return max(count, 1)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                nodeHeader
                Divider()
                buildVerifySection
                Divider()
                structureSection
                if !node.alternates.isEmpty {
                    Divider()
                    branchSection
                }
                Divider()
                statusSection
                Divider()
                navigationSection
                if node.issue != nil {
                    Divider()
                    issueSection
                }
                if let spec {
                    Divider()
                    specSection(spec)
                }
                if !code.isEmpty {
                    Divider()
                    codeSection
                }
                Spacer(minLength: 12)
                Divider()
                deleteSection
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var nodeHeader: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(node.text.isEmpty ? "(empty)" : node.text)
                .font(.headline)
                .foregroundStyle(node.text.isEmpty ? .tertiary : .primary)
                .lineLimit(4)
            Text(file.name)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var buildVerifySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button("Build") { perform(.build) }
                .help(buildCount == 1
                    ? "Have the agent build this line"
                    : "Have the agent build the \(buildCount) lines here that still need building")
                .disabled(node.text.isEmpty)
            Button(node.issue == nil ? "Verify" : "Verify Again") { perform(.verify) }
                .help("Check this line against the product")
                .disabled(node.text.isEmpty)
            Button("Report Bug") { reportBug() }
                .help("Describe what the product does wrong so the next build can fix it")
                .disabled(node.text.isEmpty)
        }
        .padding(12)
    }

    private func reportBug() {
        let alert = NSAlert()
        alert.messageText = "Report Bug"
        alert.informativeText = "Describe what the product does wrong. The next build will fix it."
        alert.addButton(withTitle: "Report")
        alert.addButton(withTitle: "Cancel")

        let textField = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        textField.placeholderString = "Describe what's wrong…"
        alert.accessoryView = textField
        alert.window.initialFirstResponder = textField

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let description = textField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !description.isEmpty else { return }
        perform(.reportBug(description))
    }

    private var structureSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button("Add Child") { perform(.addChild) }
            Button("Add Branch") { perform(.addBranch) }
            if !node.children.isEmpty {
                Button("Show All Children") { perform(.expandAll) }
            }
        }
        .padding(12)
    }

    private var branchSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Branches")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            BranchMenu(node: node, perform: { action in project.perform(action, on: node, in: file) })
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Status")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            Picker("Status", selection: Binding(
                get: { node.status },
                set: { _ = project.perform(.setStatus($0), on: node, in: file) }
            )) {
                ForEach(NodeStatus.allCases) { status in
                    Text(status.label).tag(status)
                }
            }
            .labelsHidden()
            .fixedSize()
        }
        .padding(12)
    }

    private var navigationSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button("Navigate To") { perform(.navigateTo) }
                .help("View this line as the root of the tree")
            Button("Expand with AI") { perform(.expandWithAI) }
                .help("Break this line down into sub-processes using AI")
                .disabled(node.text.isEmpty)
        }
        .padding(12)
    }

    private var issueSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(node.isBug ? "Bug" : "Issue", systemImage: node.isBug ? "ant" : "questionmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            if let issue = node.issue {
                Text(issue)
                    .font(.callout)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 4)
            }
            Button("Mark as Verified") { perform(.markVerified) }
            Button("Dismiss Problem") { perform(.dismissIssue) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// What the line means and the cases it has to satisfy, written before any code and checked by verification.
    private func specSection(_ spec: LineSpec) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("What it does")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Spacer()
                if spec.isApproved {
                    Label("Accepted", systemImage: "checkmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .labelStyle(.titleAndIcon)
                }
            }
            if !spec.isApproved {
                Text("Nothing is built from this until you accept it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Accept") { perform(.approveSpec) }
                    .help("Build from this reading of the line")
            }
            if spec.sourceHash != SpecStore.sourceHash(of: node) {
                Label("Written for earlier text. The next build works it out again.", systemImage: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(spec.behavior, id: \.self) { sentence in
                Text(sentence)
                    .font(.callout)
                    .textSelection(.enabled)
            }
            if !spec.cases.isEmpty {
                Text("Cases")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .padding(.top, 4)
                ForEach(Array(spec.cases.enumerated()), id: \.offset) { index, check in
                    Text("\(index + 1). \(check)")
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var codeSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Code")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            ForEach(code, id: \.self) { location in
                Button {
                    perform(.openCode(location))
                } label: {
                    Text(location.summary)
                        .font(.callout)
                        .multilineTextAlignment(.leading)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.link)
                .help("Open in editor")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var deleteSection: some View {
        Button("Delete", role: .destructive) { perform(.delete) }
            .padding(12)
    }
}
