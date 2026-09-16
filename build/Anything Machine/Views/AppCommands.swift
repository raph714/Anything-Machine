import SwiftUI

extension FocusedValues {
    @Entry var project: Project?
}

struct AppCommands: Commands {
    @FocusedValue(\.project) private var project
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Instruction File") { project?.isShowingNewFile = true }
                .keyboardShortcut("n")
                .disabled(project == nil)
            Button("New Project…") {
                if let url = ProjectPanels.newProject() { openWindow(value: url) }
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("Import Folder…") {
                if let project { ProjectPanels.importFolder(into: project) }
            }
            .disabled(project == nil || project?.build.isBusy == true)
            Button("Open Project…") {
                if let url = ProjectPanels.openProject() { openWindow(value: url) }
            }
            .keyboardShortcut("o")
        }

        CommandGroup(replacing: .saveItem) {
            Button("Save") { project?.save() }
                .keyboardShortcut("s")
                .disabled(project == nil)
            Button("Reload from Disk") { project?.reload() }
                .disabled(project == nil)
        }

        CommandMenu("Editor") {
            Button("Indent") { project?.performOnFocusedNode(.key(.indent, caret: .max)) }
                .keyboardShortcut("]")
            Button("Outdent") { project?.performOnFocusedNode(.key(.outdent, caret: .max)) }
                .keyboardShortcut("[")
            Divider()
            Button("Move Line Up") { project?.performOnFocusedNode(.moveUp) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            Button("Move Line Down") { project?.performOnFocusedNode(.moveDown) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            Divider()
            Button("Add Child") { project?.performOnFocusedNode(.addChild) }
                .keyboardShortcut(.return, modifiers: [.command])
            Button("Add Branch") { project?.performOnFocusedNode(.addBranch) }
                .keyboardShortcut("b", modifiers: [.command, .option])
            Divider()
            Button("Delete Line") { project?.performOnFocusedNode(.delete) }
                .keyboardShortcut("k", modifiers: [.command, .shift])
        }

        CommandMenu("Product") {
            Button("Build and Run") { project?.build.buildAndRun() }
                .keyboardShortcut("r")
                .disabled(project == nil || project?.build.isBusy == true)
            Button("Build") { project?.build.build() }
                .keyboardShortcut("b")
                .disabled(project == nil || project?.build.isBusy == true)
            Button("Check") { project?.build.check() }
                .keyboardShortcut("b", modifiers: [.command, .shift])
                .disabled(project == nil || project?.build.isBusy == true)
            Button("Verify") { project?.build.verify() }
                .keyboardShortcut("u")
                .disabled(project == nil || project?.build.isBusy == true)
            Button("Verify All Again") { project?.build.verify(all: true) }
                .keyboardShortcut("u", modifiers: [.command, .option])
                .disabled(project == nil || project?.build.isBusy == true)
            Button("Run Without Building") { project?.build.run() }
                .keyboardShortcut("r", modifiers: [.command, .control])
                .disabled(project == nil || project?.build.isBusy == true)
            Button("Stop") { project?.build.stop() }
                .keyboardShortcut(".")
                .disabled(project?.build.isBusy != true)
            Divider()
            Button("Import Existing Files") { project?.build.importExisting() }
                .disabled(project?.state.needsImport != true || project?.build.isBusy == true)
            Button("Usage…") { project?.isShowingUsage = true }
                .disabled(project == nil)
            Button("Agent Settings…") { project?.isShowingAgentSettings = true }
                .disabled(project == nil)
        }
    }
}
