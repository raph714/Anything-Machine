import AppKit
import Observation
import os
import SwiftUI
import UniformTypeIdentifiers

@Observable
final class RecentProjects {
    static let shared = RecentProjects()
    private static let defaultsKey = "recentProjects"
    private static let limit = 10

    private(set) var urls: [URL]

    private init() {
        let paths = UserDefaults.standard.stringArray(forKey: Self.defaultsKey) ?? []
        urls = paths.map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    func add(_ url: URL) {
        urls.removeAll { $0.path == url.path }
        urls.insert(url, at: 0)
        urls = Array(urls.prefix(Self.limit))
        persist()
    }

    func remove(_ url: URL) {
        urls.removeAll { $0.path == url.path }
        persist()
    }

    private func persist() {
        UserDefaults.standard.set(urls.map(\.path), forKey: Self.defaultsKey)
    }
}

enum ProjectPanels {
    static let projectType = UTType(filenameExtension: Project.fileExtension) ?? .json

    /// Asks for a name and location, then creates a project folder with its project file. Returns the project file.
    static func newProject() -> URL? {
        let panel = NSSavePanel()
        panel.title = "New Project"
        panel.prompt = "Create"
        panel.nameFieldLabel = "Project Name:"
        panel.nameFieldStringValue = "My Project"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            return try Project.create(at: url)
        } catch {
            NSAlert(error: error).runModal()
            return nil
        }
    }

    /// Asks for the folder holding an existing product, makes it the project's product,
    /// and has an agent replace the project's instructions with ones describing it.
    static func importFolder(into project: Project) {
        guard !project.build.isBusy else {
            NSSound.beep()
            return
        }

        let panel = NSOpenPanel()
        panel.title = "Import Folder"
        panel.message = "Choose the folder that holds the existing product. An agent will write instructions describing it, and its files stay where they are."
        panel.prompt = "Import"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = project.rootURL
        guard panel.runModal() == .OK, let folder = panel.url else {
            Logger.anythingMachine.info("Import cancelled in the folder panel")
            return
        }

        let existing = project.files.filter { !$0.activeNodes.isEmpty }
        if !existing.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Replace this project's instructions?"
            alert.informativeText = "\(existing.map(\.relativePath).joined(separator: ", ")) will move to the Trash, and \(project.state.agent.displayName) will write new instructions describing “\(folder.lastPathComponent)”. Its files stay where they are."
            alert.addButton(withTitle: "Replace")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else {
                Logger.anythingMachine.info("Import cancelled at the replace confirmation")
                return
            }
        }

        do {
            try project.beginImport(from: folder)
            project.build.importExisting()
        } catch {
            Logger.anythingMachine.error("Import couldn't start: \(error.localizedDescription, privacy: .public)")
            NSAlert(error: error).runModal()
        }
    }

    static func openProject() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Open Project"
        panel.message = "Choose an Anything Machine project file (.\(Project.fileExtension))."
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [projectType]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }
}

struct WelcomeView: View {
    let onOpen: (URL) -> Void
    private let recents = RecentProjects.shared

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 16) {
                Spacer()
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 96, height: 96)
                Text("Anything Machine")
                    .font(.largeTitle.bold())
                Text("Write instructions. Build anything.")
                    .foregroundStyle(.secondary)
                Spacer()
                VStack(alignment: .leading, spacing: 10) {
                    WelcomeButton(title: "New Project…", systemImage: "plus.square") {
                        if let url = ProjectPanels.newProject() { onOpen(url) }
                    }
                    WelcomeButton(title: "Open Project…", systemImage: "folder") {
                        if let url = ProjectPanels.openProject() { onOpen(url) }
                    }
                }
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .padding(32)

            Divider()

            Group {
                if recents.urls.isEmpty {
                    Text("No Recent Projects")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(recents.urls, id: \.self) { url in
                        Button {
                            onOpen(url)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(url.deletingPathExtension().lastPathComponent)
                                Text(url.deletingLastPathComponent().path(percentEncoded: false))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Remove from Recents") { recents.remove(url) }
                        }
                    }
                }
            }
            .frame(width: 280)
        }
        .frame(minWidth: 720, minHeight: 420)
        .navigationTitle("Welcome")
    }
}

private struct WelcomeButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .frame(width: 220, alignment: .leading)
                .padding(.vertical, 8)
                .padding(.horizontal, 12)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }
}
