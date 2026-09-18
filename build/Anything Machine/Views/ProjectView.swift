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
    @AppStorage("showInspector") private var showInspector = true
    @AppStorage("inspectorWidth") private var inspectorWidth = 260.0
    @State private var draggedLogHeight: Double?
    @State private var draggedInspectorWidth: Double?
    @State private var newFileName = ""

    private var build: BuildSystem { project.build }

    var body: some View {
        NavigationSplitView {
            NavigatorView(project: project)
                .navigationSplitViewColumnWidth(min: 180, ideal: 230)
        } detail: {
            GeometryReader { geometry in
                let maxLog = max(geometry.size.height - 180, 80)
                let logH = min(max(draggedLogHeight ?? logHeight, 80), maxLog)
                let inspW = draggedInspectorWidth ?? inspectorWidth
                let maxInsp = max(geometry.size.width - 400, 200)

                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        EditorPane(project: project)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                        if showLog {
                            Divider()
                            LogResizeHandle(height: logH, maximum: maxLog) { newHeight in
                                draggedLogHeight = newHeight
                            } onEnd: { newHeight in
                                logHeight = newHeight
                                draggedLogHeight = nil
                            }
                            LogView(build: build)
                                .frame(height: logH)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if showInspector {
                        InspectorResizeHandle(width: inspW, maximum: maxInsp) { w in
                            draggedInspectorWidth = w
                        } onEnd: { w in
                            inspectorWidth = w
                            draggedInspectorWidth = nil
                        }
                        InspectorView(project: project)
                            .frame(width: inspW)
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
                showInspector.toggle()
            } label: {
                Label("Inspector", systemImage: "sidebar.right")
            }
            .help(showInspector ? "Hide Inspector" : "Show Inspector")

            Button {
                showLog.toggle()
            } label: {
                Label("Log", systemImage: "rectangle.bottomthird.inset.filled")
            }
            .help(showLog ? "Hide Log" : "Show Log")
        }
    }
}

/// Vertical grab bar between the editor and the inspector. Dragging it sets the inspector's width.
private struct InspectorResizeHandle: View {
    let width: Double
    let maximum: Double
    let onDrag: (Double) -> Void
    let onEnd: (Double) -> Void

    @State private var widthWhenDragStarted: Double?

    var body: some View {
        // The divider sits directly in the window's HStack, so it draws as a thin vertical line.
        // A wider, invisible grip on top of it takes the drag.
        Divider()
            .overlay {
                Rectangle()
                    .fill(Color.clear)
                    .frame(width: 6)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { drag in
                                let start = widthWhenDragStarted ?? width
                                widthWhenDragStarted = start
                                onDrag(min(max(start - drag.translation.width, 160), maximum))
                            }
                            .onEnded { drag in
                                let start = widthWhenDragStarted ?? width
                                widthWhenDragStarted = nil
                                onEnd(min(max(start - drag.translation.width, 160), maximum))
                            }
                    )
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
