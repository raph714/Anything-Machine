import SwiftUI

/// Loads a project from disk and shows it, or explains why it couldn't.
struct ProjectHost: View {
    let url: URL
    let onClose: () -> Void

    @State private var project: Project?
    @State private var error: String?

    var body: some View {
        Group {
            if let project {
                ProjectView(project: project)
            } else if let error {
                ContentUnavailableView {
                    Label("Couldn't Open Project", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Back to Welcome", action: onClose)
                }
            } else {
                ProgressView()
            }
        }
        .task(id: url) {
            do {
                let opened = try Project.open(url)
                if opened.fileURL.path != url.path {
                    RecentProjects.shared.remove(url)
                }
                RecentProjects.shared.add(opened.fileURL)
                project = opened
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct ProjectView: View {
    @Bindable var project: Project
    @AppStorage("showLog") private var showLog = true
    @AppStorage("logHeight") private var logHeight = 220.0
    /// The height while a drag is in progress, so the stored one is written once at the end.
    @State private var draggedLogHeight: Double?
    @State private var newFileName = ""

    private var build: BuildSystem { project.build }

    var body: some View {
        NavigationSplitView {
            NavigatorView(project: project)
                .navigationSplitViewColumnWidth(min: 180, ideal: 230)
        } detail: {
            // The log's height is ours to keep, not a split view's to redistribute.
            GeometryReader { geometry in
                let maximum = max(geometry.size.height - 180, 80)
                let height = min(max(draggedLogHeight ?? logHeight, 80), maximum)
                VStack(spacing: 0) {
                    EditorPane(project: project)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if showLog {
                        Divider()
                        LogResizeHandle(height: height, maximum: maximum) { newHeight in
                            draggedLogHeight = newHeight
                        } onEnd: { newHeight in
                            logHeight = newHeight
                            draggedLogHeight = nil
                        }
                        LogView(build: build)
                            .frame(height: height)
                    }
                }
            }
        }
        .navigationTitle(project.name)
        .toolbar { toolbar }
        .focusedSceneValue(\.project, project)
        .sheet(isPresented: $project.isShowingAgentSettings) {
            AgentSettingsView(project: project)
        }
        .sheet(isPresented: $project.isShowingUsage) {
            UsageView(project: project)
        }
        .alert("New Instruction File", isPresented: $project.isShowingNewFile) {
            TextField("Name", text: $newFileName)
            Button("Create") {
                do {
                    try project.newFile(named: newFileName)
                } catch {
                    NSAlert(error: error).runModal()
                }
                newFileName = ""
            }
            Button("Cancel", role: .cancel) { newFileName = "" }
        }
        .task {
            await AgentCenter.shared.refreshIfNeeded()
            if project.state.needsImport {
                build.importExisting()
            }
        }
        .onDisappear { project.save() }
        .onReceive(NotificationCenter.default.publisher(for: .openNodeLink)) { notification in
            guard let lineID = notification.object as? String,
                  let line = project.locate(lineID: lineID) else { return }
            project.selectedURL = line.file.url
            project.editor.rootNodeID = nil
            project.editor.focus(line.node)
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button {
                build.buildAndRun()
            } label: {
                Label("Build and Run", systemImage: "play.fill")
            }
            .help("Build what changed, then run (⌘R)")
            .disabled(build.isBusy)

            Button {
                build.stop()
            } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .help("Stop (⌘.)")
            .disabled(!build.isBusy)
        }

        ToolbarItem(placement: .principal) {
            HStack(spacing: 8) {
                if build.isBusy {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(build.statusMessage)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                Picker("Agent", selection: Binding(get: { project.state.agent }, set: { project.setAgent($0) })) {
                    ForEach(AgentKind.allCases) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .pickerStyle(.inline)
                Divider()
                Button("Agent Settings…") { project.isShowingAgentSettings = true }
            } label: {
                let ready = AgentCenter.shared.status(of: project.state.agent)?.isReady ?? true
                Label(project.state.agent.displayName, systemImage: ready ? "cpu" : "exclamationmark.triangle")
            }
            .help("Which agent builds this project")

            Button {
                showLog.toggle()
            } label: {
                Label("Log", systemImage: "rectangle.bottomthird.inset.filled")
            }
            .help(showLog ? "Hide Log" : "Show Log")
        }
    }
}

/// The grab bar between the editor and the log. Dragging it sets the log's height, which is kept until it's dragged again.
private struct LogResizeHandle: View {
    let height: Double
    let maximum: Double
    let onDrag: (Double) -> Void
    let onEnd: (Double) -> Void

    @State private var heightWhenDragStarted: Double?

    var body: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(height: 6)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
            }
            .gesture(
                // Window coordinates, so the handle sliding under the cursor can't feed back into the drag.
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { drag in
                        let start = heightWhenDragStarted ?? height
                        heightWhenDragStarted = start
                        onDrag(min(max(start - drag.translation.height, 80), maximum))
                    }
                    .onEnded { drag in
                        let start = heightWhenDragStarted ?? height
                        heightWhenDragStarted = nil
                        onEnd(min(max(start - drag.translation.height, 80), maximum))
                    }
            )
    }
}

/// The top half of the split: an instruction file, a file preview, or a placeholder.
/// It stays one view whatever it shows, so the log keeps the height the person gave it.
private struct EditorPane: View {
    let project: Project

    @ViewBuilder
    var body: some View {
        if let file = project.selectedFile {
            TreeEditorView(file: file, project: project)
                .id(file.id)
        } else if let url = project.selectedURL, FileManager.default.fileExists(atPath: url.path) {
            FilePreviewView(url: url, project: project)
        } else if case .importing = project.build.phase {
            ContentUnavailableView {
                Label("Importing", systemImage: "square.and.arrow.down")
            } description: {
                Text("\(project.state.agent.displayName) is reading the existing files and writing instructions that describe them. New instruction files appear on the left as they're written.")
            }
        } else {
            ContentUnavailableView {
                Label("No File Selected", systemImage: "doc.plaintext")
            } description: {
                Text("Choose a file, or create an instruction file.")
            } actions: {
                Button("New Instruction File") { project.isShowingNewFile = true }
            }
        }
    }
}
