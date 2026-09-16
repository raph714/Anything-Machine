import AppKit
import Quartz
import SwiftUI

/// Shows any project file that isn't an instruction file, using Quick Look.
/// Product files also show the instruction lines they were built from.
struct FilePreviewView: View {
    let url: URL
    let project: Project

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                    .resizable()
                    .frame(width: 16, height: 16)
                Text(relativePath)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Open with Default App") {
                    NSWorkspace.shared.open(url)
                }
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Image(systemName: "folder")
                }
                .help("Show in Finder")
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            if let productPath = project.productPath(for: url) {
                BuiltFromBar(project: project, productPath: productPath)
                Divider()
            }
            // The file tree is rebuilt whenever something in the folder changes, so the preview refreshes with it.
            QuickLookPreview(url: url, refreshToken: ObjectIdentifier(project.fileTree.root))
        }
    }

    private var relativePath: String {
        let root = project.rootURL.path + "/"
        return url.path.hasPrefix(root) ? String(url.path.dropFirst(root.count)) : url.lastPathComponent
    }
}

/// The instruction lines that claim a product file, from the map.
private struct BuiltFromBar: View {
    let project: Project
    let productPath: String

    var body: some View {
        let traced = project.tracedLines(forProductFile: productPath)
        let stale = project.map.isStale(productFile: productPath, buildURL: project.buildURL)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Built From")
                    .font(.subheadline.weight(.semibold))
                if stale {
                    Label("Changed since it was mapped", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .help("This file changed outside a build or verification, so its mapped locations may be out of date.")
                }
                Spacer()
            }

            if traced.isEmpty {
                Text("No instruction line claims this file.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(traced) { line in
                            TracedLineRow(line: line) {
                                guard let file = line.file, let node = line.node else { return }
                                project.selectedURL = file.url
                                project.editor.focus(node)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct TracedLineRow: View {
    let line: TracedLine
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let node = line.node {
                    StatusDot(status: node.status, hasIssue: node.issue != nil, verification: node.verification)
                } else {
                    Image(systemName: "minus.circle")
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 14)
                        .help("This line was removed. The next build removes its code.")
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(line.text)
                        .lineLimit(1)
                        .strikethrough(line.node == nil)
                    Text("\(line.instructionPath) · " + line.locations.map { $0.symbol ?? $0.summary }.joined(separator: ", "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(line.node == nil)
    }
}

private struct QuickLookPreview: NSViewRepresentable {
    let url: URL
    let refreshToken: ObjectIdentifier

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> QLPreviewView {
        let view: QLPreviewView = QLPreviewView(frame: .zero, style: .normal)
        view.autostarts = true
        view.previewItem = url as NSURL
        context.coordinator.refreshToken = refreshToken
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        let current = (view.previewItem as? NSURL).map { $0 as URL }
        if current != url {
            view.previewItem = url as NSURL
        } else if context.coordinator.refreshToken != refreshToken {
            view.refreshPreviewItem()
        }
        context.coordinator.refreshToken = refreshToken
    }

    static func dismantleNSView(_ view: QLPreviewView, coordinator: Coordinator) {
        // Calling close() here asserts when Quick Look already deactivated the view on leaving the window.
        view.previewItem = nil
    }

    final class Coordinator {
        var refreshToken: ObjectIdentifier?
    }
}
