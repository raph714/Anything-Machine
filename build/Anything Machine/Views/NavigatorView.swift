import AppKit
import SwiftUI

struct NavigatorView: View {
    @Bindable var project: Project

    var body: some View {
        List(selection: $project.selectedURL) {
            Section(project.name) {
                OutlineGroup(project.fileTree.items, children: \.children) { node in
                    FileRow(node: node, project: project)
                        .tag(node.url)
                        .contextMenu {
                            Button("Show in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([node.url])
                            }
                            Button("Open with Default App") {
                                NSWorkspace.shared.open(node.url)
                            }
                            Divider()
                            Button("Move to Trash", role: .destructive) {
                                do {
                                    try project.moveToTrash(node.url)
                                } catch {
                                    NSAlert(error: error).runModal()
                                }
                            }
                        }
                }
            }

            let duplicates = project.duplicateLines
            if !duplicates.isEmpty {
                Section("Duplicate Lines") {
                    ForEach(duplicates, id: \.node.id) { duplicate in
                        Button {
                            project.selectedURL = duplicate.file.url
                            project.editor.focus(duplicate.node)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Label(duplicate.node.text, systemImage: "xmark.octagon.fill")
                                    .foregroundStyle(.red)
                                    .lineLimit(1)
                                Text(duplicate.file.relativePath)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                        .help("Other lines link to a line by its text. Change the copy to refer to the original, like \"see permissions\". Builds are blocked until then.")
                    }
                }
            }

            let issues = project.nodesWithIssues
            if !issues.isEmpty {
                Section("Issues") {
                    ForEach(issues, id: \.node.id) { issue in
                        Button {
                            project.selectedURL = issue.file.url
                            project.editor.focus(issue.node)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Label(issue.node.text, systemImage: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.red)
                                    .lineLimit(1)
                                Text(issue.node.issue ?? "")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

        }
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(project.loadErrors + [project.lastSaveError].compactMap { $0 }, id: \.self) { error in
                    Label(error, systemImage: "exclamationmark.octagon.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                HStack {
                    Button {
                        project.isShowingNewFile = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.borderless)
                    .help("New Instruction File")
                    Spacer()
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([project.fileURL])
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.borderless)
                    .help("Show Project in Finder")
                }
            }
            .padding(10)
        }
    }
}

private struct FileRow: View {
    let node: FileTreeNode
    let project: Project

    var body: some View {
        let remaining = node.isDirectory
            ? 0
            : project.instructionFile(at: node.url)?.activeNodes.filter { !$0.text.isEmpty && $0.status != .implemented }.count ?? 0

        Label {
            Text(node.name)
                .lineLimit(1)
                .truncationMode(.middle)
        } icon: {
            Image(nsImage: node.icon)
                .resizable()
                .frame(width: 16, height: 16)
        }
        .badge(remaining)
    }
}
