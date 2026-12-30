import SwiftUI
import AppKit
import Combine
import UniformTypeIdentifiers
import ChauffeurCore

struct PendingTerminalTab: Identifiable {
    let id = UUID()
    let folderID: UUID
    let path: String
    let title: String
}

@MainActor final class ProjectLayout: ObservableObject {
    @Published var state: WindowState
    @Published var search = ""
    /// The Repositories filter. Not saved: a reopened window lists everything.
    @Published var repositorySearch = ""
    @Published var detailsVisible = false
    /// Tabs the user closed. Saved with the window so a kept finished session
    /// does not come back as a tab after a restart.
    @Published var closedSessionIDs = Set<UUID>() {
        didSet {
            let saved = closedSessionIDs.sorted { $0.uuidString < $1.uuidString }
            if state.closedSessionTabs != saved { state.closedSessionTabs = saved }
        }
    }
    @Published var newTabPresented = false
    @Published var pendingTabs: [PendingTerminalTab] = []
    var controllers: [UUID: TerminalController] = [:]
    /// Each checkout's Changes view, so its selection and open files survive switching away.
    private var changes: [String: WorktreeChangesModel] = [:]
    /// The Changes view covers the terminal. The window sets this, as only some checkouts have one.
    var showingChanges = false
    func changesModel(folderID: UUID, path: String) -> WorktreeChangesModel {
        if let model = changes[path] { return model }
        let model = WorktreeChangesModel(projectID: state.id, folderID: folderID, path: path); changes[path] = model
        return model
    }
    /// The browser a session's team opens links in; the window supplies it from the app model.
    var linkBrowser: (UUID) -> LinkBrowser? = { _ in nil }
    weak var window: NSWindow?
    var loaded = false
    /// The session whose terminal should take the keyboard after a tab change,
    /// held until its view exists so typing reaches the CLI straight away.
    private var focusRequest: UUID?
    init(projectID: UUID) { state = WindowState(projectID: projectID) }
    var selectedFolderID: UUID? { state.selectedFolderID }
    var selectedWorktreePath: String? { state.selectedWorktreePath }
    func controller(for id: UUID, scrollback: Int, style: TerminalStyle) -> TerminalController {
        if let controller = controllers[id] { return controller }
        let controller = TerminalController(sessionID: id, scrollback: scrollback, style: style); controllers[id] = controller
        controller.linkBrowser = { [weak self] in self?.linkBrowser(id) }
        return controller
    }
    /// Selects a checkout. A `nil` path shows the repository overview. The
    /// current session stays selected when it already runs in that checkout;
    /// otherwise the tab last selected there is shown, then the first live session.
    func selectCheckout(folderID: UUID, path: String?, sessions: [Session], remembered: UUID? = nil) {
        state.selectedFolderID = folderID
        state.selectedWorktreePath = path
        if let current = state.selectedSessionID, sessions.contains(where: { $0.id == current }) { requestFocus(current); return }
        state.selectedSessionID = path == nil ? nil : WorktreeSessions.selection(in: sessions, selectedID: remembered)
        requestFocus(state.selectedSessionID)
    }
    /// Shows a session's terminal. Without `reveal`, the Changes view stays up if it is open.
    func selectSession(_ id: UUID, folderID: UUID?, path: String?, reveal: Bool = true) {
        if reveal { state.showsChanges = false }
        state.selectedFolderID = folderID
        state.selectedWorktreePath = path
        closedSessionIDs.remove(id)
        state.selectedSessionID = id
        requestFocus(id)
    }
    /// Focuses a terminal that is already on screen, otherwise records the
    /// request for the next synchronization: a just-selected session has no
    /// view yet, and a just-launched one is not in the snapshot yet either.
    private func requestFocus(_ id: UUID?) {
        focusRequest = id
        guard let id, let controller = controllers[id], controller.view.window != nil else { return }
        focusRequest = nil
        controller.focus()
    }
    func synchronizeTerminals(model: AppModel) {
        let visible = showingChanges ? nil : state.selectedSessionID.flatMap { model.session($0)?.state.isLive == true ? $0 : nil }
        for (id, controller) in controllers where id != visible { controller.detach() }
        guard let visible else { return }
        let controller = controller(for: visible, scrollback: model.snapshot.settings.scrollbackLines, style: model.terminalStyle)
        controller.attach(socketPath: model.socketPath)
        if focusRequest == visible { focusRequest = nil; controller.focus() }
    }
}

extension UTType {
    /// Only sidebar rows offer it, so drags from elsewhere, such as text from another app, never reach a sidebar drop.
    static let chauffeurSidebarItem = UTType(exportedAs: "dev.chauffeur.sidebar-item")
}

/// Accepts sidebar drags on a row. Where the pointer sits on the row picks
/// the destination, shown as a line above or below it, or an outline for into.
/// Confirms restarting a running agent: it quits, interrupting any turn, and resumes its conversation.
private struct RestartSessionConfirmation: ViewModifier {
    @Binding var session: Session?
    let restart: (Session) -> Void
    func body(content: Content) -> some View {
        content.confirmationDialog("Restart \(session?.title ?? "session")?", isPresented: Binding(get: { session != nil }, set: { if !$0 { session = nil } }), titleVisibility: .visible) {
            Button("Restart Session") { if let session { restart(session) }; session = nil }
            Button("Cancel", role: .cancel) { session = nil }
        } message: { Text("The agent quits and resumes the same conversation, picking up an updated CLI and Chauffeur's tools. A turn in progress is interrupted.") }
    }
}

private struct SidebarDropModifier: ViewModifier {
    /// The destination for a pointer at a fraction of the row's height.
    let destination: (CGFloat) -> RepositoryDestination
    /// Whether a sidebar drag is under way; when it ends, every row drops its indicator,
    /// as a late hover update can follow the drop.
    let dragging: Bool
    /// Whether the item being dragged may land there; false when nothing from the sidebar is.
    let accepts: (RepositoryDestination) -> Bool
    let drop: (String, RepositoryDestination) -> Void
    @State private var height: CGFloat = 0
    @State private var hovered: RepositoryDestination?
    /// How far the drop area reaches into the gaps between sidebar rows, so no pointer position falls between targets.
    private let reach: CGFloat = 5
    func body(content: Content) -> some View {
        content
            .padding(.vertical, reach).contentShape(Rectangle())
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .onDrop(of: [.chauffeurSidebarItem], delegate: Delegate(destination: { destination(height > 0 ? $0 / height : 0.5) }, accepts: accepts, drop: drop, hovered: $hovered))
            .onChange(of: dragging) { _, dragging in if !dragging { hovered = nil } }
            .overlay(alignment: hovered.map { if case .after = $0 { .bottom } else { .top } } ?? .top) {
                switch dragging ? hovered : nil {
                case .into: RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: 2).padding(.vertical, reach - 1).allowsHitTesting(false)
                case .after, .before, .end: Rectangle().fill(Color.accentColor).frame(height: 2).allowsHitTesting(false)
                case nil: EmptyView()
                }
            }
            .padding(.vertical, -reach)
    }
    private struct Delegate: DropDelegate {
        let destination: (CGFloat) -> RepositoryDestination
        let accepts: (RepositoryDestination) -> Bool
        let drop: (String, RepositoryDestination) -> Void
        @Binding var hovered: RepositoryDestination?
        func dropUpdated(info: DropInfo) -> DropProposal? {
            let candidate = destination(info.location.y)
            hovered = accepts(candidate) ? candidate : nil
            return DropProposal(operation: hovered == nil ? .forbidden : .move)
        }
        func dropExited(info: DropInfo) { hovered = nil }
        func performDrop(info: DropInfo) -> Bool {
            defer { hovered = nil }
            guard let destination = hovered, let provider = info.itemProviders(for: [.chauffeurSidebarItem]).first else { return false }
            // The payload, not the drag the sidebar last started, names the item: a cancelled drag leaves that behind.
            nonisolated(unsafe) let drop = drop
            _ = provider.loadDataRepresentation(for: .chauffeurSidebarItem) { data, _ in
                guard let payload = data.map({ String(decoding: $0, as: UTF8.self) }) else { return }
                Task { @MainActor in drop(payload, destination) }
            }
            return true
        }
    }
}

/// Observes the whole app model but hands the window content only its
/// project's model, so the content redraws only when that project changes.
struct ProjectWindow: View {
    @EnvironmentObject private var model: AppModel
    let projectID: UUID
    var body: some View { ProjectWindowContent(model: model, projectModel: model.projectModel(projectID)).equatable() }
}

private struct ProjectWindowContent: View, Equatable {
    /// Unobserved: read for actions only. Displayed state comes from `projectModel`.
    let model: AppModel
    @ObservedObject var projectModel: ProjectModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @StateObject private var layout: ProjectLayout
    let projectID: UUID
    private struct LaunchSheet: Identifiable {
        let id = UUID()
        let folderID: UUID?
        let worktreeID: UUID?
        let newWorktree: Bool
    }
    @State private var launchSheet: LaunchSheet?
    @State private var editingProject = false
    @State private var editingGroups = false
    private struct WorktreeSheet: Identifiable {
        let id = UUID()
        let folderID: UUID?
    }
    private struct FolderSheet: Identifiable { let id: UUID }
    @State private var worktreeSheet: WorktreeSheet?
    @State private var settingsSheet: FolderSheet?
    /// Checkouts whose setup script is running after Run Setup Script.
    @State private var runningSetup = Set<String>()
    /// Collapsed repositories and repository groups, by ID.
    @State private var collapsedRepositories = Set<UUID>()
    @State private var hiddenSectionExpanded = false
    private enum SidebarRowID: Hashable {
        case group(UUID)
        case repository(UUID)
        case worktree(UUID, String)
    }
    /// The sidebar item being dragged, so rows can show where it may land.
    @State private var draggedSidebarItem: UUID?
    /// The group name prompt: renames `groupID`, or creates a group, inside
    /// `parentID` or in place of `itemID`, which then moves into it.
    private struct GroupNaming {
        var groupID: UUID?
        var parentID: UUID?
        var itemID: UUID?
    }
    @State private var groupNaming: GroupNaming?
    @State private var groupName = ""
    private struct SidebarReveal: Identifiable {
        let id = UUID()
        let row: SidebarRowID
    }
    @State private var sidebarReveal: SidebarReveal?
    @State private var pendingWorktree: Worktree?
    @State private var deletingCheckout: CheckoutRow?
    @State private var deletionPreview = WorktreeDeletionPreview(hasChanges: false)
    @State private var checkingDeletion = false
    /// Canonical paths of checkouts whose deletion is still running.
    @State private var deletingWorktrees = Set<String>()
    /// The finished worktrees a repository's "Delete Finished Worktrees…" is confirming.
    private struct FinishedDeletion: Identifiable {
        let id = UUID()
        let rows: [CheckoutRow]
    }
    @State private var deletingFinished: FinishedDeletion?
    private struct TabClosure {
        let session: Session
        let command: String?
    }
    @State private var closingTab: TabClosure?
    @State private var checkingTab = false
    @State private var tabError: String?
    @State private var deletingSession: Session?
    @State private var restartingSession: Session?
    @State private var clearingFinished: [Session]?
    @State private var recentConversationsRow: CheckoutRow?
    @State private var editingNote: CheckoutRow?
    @State private var renamingSession: Session?
    @State private var suspendingProject = false
    @State private var renameTitle = ""
    /// The terminals' background opacity; below 1 the window lets the desktop through terminal areas.
    @State private var terminalOpacity = 1.0
    @FocusState private var searchFocused: Bool
    @FocusState private var repositorySearchFocused: Bool
    init(model: AppModel, projectModel: ProjectModel) {
        self.model = model; self.projectModel = projectModel; projectID = projectModel.id
        _layout = StateObject(wrappedValue: ProjectLayout(projectID: projectModel.id))
    }
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.model === rhs.model && lhs.projectModel === rhs.projectModel }
    private var project: Project? { projectModel.slice.project }
    private var allSessions: [Session] { projectModel.slice.sessions }
    private var online: Bool { projectModel.slice.online }
    private func projectSession(_ id: UUID?) -> Session? { projectModel.slice.sessions.first { $0.id == id } }
    /// Sessions-mode list, narrowed by the group picker, terminal toggle and filter field.
    private var sessions: [Session] {
        allSessions.filter { (layout.state.selectedGroupID == nil || $0.groupID == layout.state.selectedGroupID) && (layout.state.showsTerminalSessions || $0.launch.preset.kind.isAgent) && (layout.search.isEmpty || $0.title.localizedCaseInsensitiveContains(layout.search) || $0.launch.workingDirectory.localizedCaseInsensitiveContains(layout.search)) }
    }
    private var worktreeRecords: [Worktree] { projectModel.slice.worktrees }
    /// Sessions a restore would resume. Any at all means the project is suspended.
    private var suspendedSessions: [Session] { allSessions.filter { $0.suspendedAt != nil }.sorted { $0.createdAt < $1.createdAt } }
    private var isSuspended: Bool { allSessions.contains { $0.suspendedAt != nil } }
    private var selectedFolder: ProjectFolder? { project?.folders.first { $0.id == layout.state.selectedFolderID && $0.registered } }
    var body: some View {
        Group {
            if let project {
                NavigationSplitView(columnVisibility: Binding(get: { layout.state.sidebarVisible ? .all : .detailOnly }, set: { layout.state.sidebarVisible = $0 != .detailOnly })) {
                    sidebar(project)
                } detail: {
                    if isSuspended {
                        VStack(spacing: 0) {
                            if !online { ServiceHealthView().padding(10).background(.orange.opacity(0.12)); Divider() }
                            ProjectSuspendedView(project: project, sessions: suspendedSessions, online: online)
                        }
                    } else {
                        VStack(spacing: 0) {
                            if !online { ServiceHealthView().padding(10).background(.orange.opacity(0.12)); Divider() }
                            header(project)
                            Divider()
                            HSplitView {
                                detailArea(project)
                                if layout.detailsVisible, !showingChanges, let session = projectSession(layout.state.selectedSessionID) { SessionSidebarView(session: session, project: project).frame(minWidth: 300, idealWidth: 340, maxWidth: 460) }
                            }
                        }.background(terminalOpacity < 1 ? Color(nsColor: .windowBackgroundColor) : .clear, aroundTerminals: true)
                    }
                }
                .navigationTitle(project.name)
                .toolbar {
                    ToolbarItemGroup {
                        ProjectTeamControl(project: project) { editingProject = true }
                        Button { showLaunch() } label: { Label("New Session", systemImage: "plus") }.disabled(!canLaunch)
                        Button { layout.detailsVisible.toggle() } label: { Label("Session Details", systemImage: "sidebar.right") }.disabled(showingChanges || projectSession(layout.state.selectedSessionID) == nil)
                        Menu {
                            Button("Project Settings…") { editingProject = true }
                            Button("Manage Groups…") { editingGroups = true }
                            Button("Manage Worktrees…") { showWorktrees(folderID: layout.selectedFolderID) }
                            Button("Open Another Project…") { openWindow(id: "welcome") }
                            Divider()
                            Button("Suspend Project…") { suspendingProject = true }
                                .disabled(!online || isSuspended || !allSessions.contains { $0.state.isLive })
                        } label: { Label("Project Actions", systemImage: "ellipsis.circle") }
                    }
                }
                .sheet(item: $launchSheet) { sheet in SessionLaunchView(project: project, initialGroupID: layout.state.selectedGroupID, initialFolderID: sheet.folderID, initialWorktreeID: sheet.worktreeID, startsInNewWorktree: sheet.newWorktree, worktreeCreated: revealCreatedWorktree) { selectSession($0) } }
                .sheet(isPresented: $editingProject) { ProjectEditor(project: project) { _ in editingProject = false } }
                .sheet(isPresented: $editingGroups) { GroupsEditor(project: project) }
                .sheet(isPresented: $suspendingProject) { SuspendProjectSheet(project: project) }
                .sheet(item: $worktreeSheet) { selection in WorktreesView(project: project, initialFolderID: selection.folderID, worktreeCreated: revealCreatedWorktree) }
                .sheet(item: $settingsSheet) { selection in RepositorySettingsView(projectID: project.id, folderID: selection.id) }
                .sheet(item: $recentConversationsRow) { row in RecentConversationsSheet(row: row, project: project, canLaunch: canLaunch(in: row)) { selectSession($0) } }
                .sheet(item: $editingNote) { row in CheckoutNoteEditor(projectID: project.id, row: row) }
                .sheet(item: $deletingCheckout) { row in
                    WorktreeDeletionSheet(row: row, preview: deletionPreview, confirm: { branch in deleteWorktree(row, branch: branch); deletingCheckout = nil }, cancel: { deletingCheckout = nil })
                }
                .sheet(item: $deletingFinished) { deletion in
                    FinishedWorktreesDeletionSheet(rows: deletion.rows, confirm: { deleteFinishedWorktrees(deletion.rows); deletingFinished = nil }, cancel: { deletingFinished = nil })
                }
                .confirmationDialog("Delete \(deletingSession?.title ?? "finished session")?", isPresented: Binding(get: { deletingSession != nil }, set: { if !$0 { deletingSession = nil } }), titleVisibility: .visible) {
                    Button("Delete Finished Session", role: .destructive) { if let session = deletingSession { deleteSession(session) }; deletingSession = nil }
                    Button("Cancel", role: .cancel) { deletingSession = nil }
                } message: { Text("Permanently deletes this session and its saved terminal history.") }
                .modifier(RestartSessionConfirmation(session: $restartingSession, restart: restartSession))
                .confirmationDialog(clearFinishedTitle, isPresented: clearingFinishedPresented, titleVisibility: .visible) {
                    Button("Clear Finished Sessions", role: .destructive, action: clearFinished)
                    Button("Cancel", role: .cancel) { clearingFinished = nil }
                } message: { Text(clearFinishedMessage) }
                .alert("Rename Session", isPresented: Binding(get: { renamingSession != nil }, set: { if !$0 { renamingSession = nil } })) {
                    TextField("Title", text: $renameTitle)
                    Button("Rename") { if let session = renamingSession { renameSession(session, to: renameTitle) }; renamingSession = nil }
                        .disabled(renameTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Cancel", role: .cancel) { renamingSession = nil }
                }
                .confirmationDialog("Close \(closingTab?.session.title ?? "session")?", isPresented: Binding(get: { closingTab != nil }, set: { if !$0 { closingTab = nil } }), titleVisibility: .visible) {
                    Button("Close Tab") { if let closing = closingTab { closeTab(closing.session) }; closingTab = nil }
                    Button("Cancel", role: .cancel) { closingTab = nil }
                } message: { Text(closeMessage(closingTab)) }
            } else {
                // One centered group: the placeholder sizes to its content so the
                // service status and button sit right under it.
                VStack(spacing: 16) {
                    if online {
                        ContentUnavailableView("Project unavailable", systemImage: "folder.badge.questionmark", description: Text("Restore the project directory or choose another project. Existing agents remain in the background service."))
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        ContentUnavailableView("Connecting…", systemImage: "bolt.horizontal.circle", description: Text("Existing agents keep running in the background service."))
                            .fixedSize(horizontal: false, vertical: true)
                        ServiceHealthView().fixedSize()
                    }
                    Button("Open Projects") { openWindow(id: "welcome") }
                }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .windowBackgroundColor), aroundTerminals: false)
            }
        }.frame(minWidth: 880, minHeight: 560)
            .overlay { if layout.newTabPresented { newTabPrompt } }
            .alert("Could not close tab", isPresented: Binding(get: { tabError != nil }, set: { if !$0 { tabError = nil } })) {
                Button("OK") { tabError = nil }
            } message: { Text(tabError ?? "") }
            .background(WindowObserver(projectID: projectID, layout: layout, translucent: terminalOpacity < 1, handleKey: handleKey, didChangeFrame: saveLayout, didShow: {
                // Wait for the native project window to be visible before
                // closing Welcome. Preserve any other project-creation draft.
                guard project != nil else { return }
                NSApp.windows.first { $0.identifier?.rawValue == "welcome" && $0.attachedSheet == nil }?.performClose(nil)
            }, didClose: {
                for controller in layout.controllers.values { controller.detach() }
                guard !model.isTerminating else { return }
                layout.state.wasOpen = false; model.saveWindow(layout.state); model.openProjects.remove(projectID)
                layout.loaded = false
            }))
            .onAppear { layout.linkBrowser = { [model] in model.linkBrowser(forSession: $0) }; restore(); consumeSessionRoute(); consumeProjectRoute(); terminalOpacity = model.terminalStyle.backgroundOpacity }
            .onChange(of: projectModel.slice.pendingSessionRoute) { _, _ in consumeSessionRoute() }
            .onChange(of: projectModel.slice.pendingProjectRoute) { _, _ in consumeProjectRoute() }
            // A route that arrived while offline (a Handoff during reconnect) gets no other trigger once this window is open.
            .onChange(of: online) { _, online in if online { restore(); consumeSessionRoute(); synchronizeTerminals() } }
            .onChange(of: layout.state) { _, _ in
                guard layout.loaded else { return }
                saveLayout(); synchronizeTerminals()
                if layout.window?.isKeyWindow == true, !showingChanges { model.recordSessionSelection(layout.state.selectedSessionID) }
            }
            // The checkout can also become available, or disappear, while Changes is selected.
            .onChange(of: showingChanges) { _, _ in if layout.loaded { synchronizeTerminals() } }
            .onChange(of: projectModel.slice.worktrees.map(\.id)) { _, ids in
                if let pendingWorktree, ids.contains(pendingWorktree.id) { self.pendingWorktree = nil }
            }
            .onChange(of: projectModel.slice.sessions) { previous, _ in
                if layout.loaded {
                    reconcileSelection(previousSessions: previous)
                    synchronizeTerminals()
                    if layout.window?.isKeyWindow == true, !showingChanges { model.recordSessionSelection(layout.state.selectedSessionID) }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
                guard let window = notification.object as? NSWindow, window === layout.window else { return }
                model.recordRecentProject(projectID)
                if !showingChanges { model.recordSessionSelection(layout.state.selectedSessionID) }
            }
            // Color wells report every step of a drag; apply the settled value.
            .onReceive(model.$terminalStyle.debounce(for: .milliseconds(120), scheduler: RunLoop.main)) { style in
                for controller in layout.controllers.values { controller.setStyle(style) }
                terminalOpacity = style.backgroundOpacity
            }
            .onReceive(NotificationCenter.default.publisher(for: .chauffeurCommand)) { notification in
                guard layout.window?.isKeyWindow == true, let command = notification.object as? String else { return }
                switch command {
                case "new-session": showLaunch()
                case "new-tab": if canLaunch { layout.newTabPresented = true }
                case "search-sessions":
                    layout.state.sidebarVisible = true
                    if layout.state.sidebarMode == .repositories { repositorySearchFocused = true } else { searchFocused = true }
                case "changes": if hasChangesView { showChanges(!layout.state.showsChanges) }
                case "find": if !showingChanges, let id = layout.state.selectedSessionID { layout.controllers[id]?.find() }
                case "font-bigger": if let id = layout.state.selectedSessionID { layout.controllers[id]?.adjustFontSize(by: 1) }
                case "font-smaller": if let id = layout.state.selectedSessionID { layout.controllers[id]?.adjustFontSize(by: -1) }
                case "font-reset": if let id = layout.state.selectedSessionID { layout.controllers[id]?.resetFontSize() }
                case "next": cycle(1)
                case "previous": cycle(-1)
                case "sidebar-next": navigateSidebar(1)
                case "sidebar-previous": navigateSidebar(-1)
                case "attention": nextAttention()
                default: break
                }
            }
    }

    // MARK: Changes

    /// The selected checkout can show commits and diffs: it exists and Git tracks it.
    private var hasChangesView: Bool {
        guard !isSuspended, let project, let folder = selectedFolder, let path = layout.selectedWorktreePath else { return false }
        let row = checkout(folder: folder, path: path, project: project)
        // A registered folder inside a repository has a row, but Git lists only the checkout around it.
        return row.isRepository && row.availability == .available && inventory(for: folder)?.entries.contains { $0.path == row.path } == true
    }
    private var showingChanges: Bool { layout.state.showsChanges && hasChangesView }
    private func synchronizeTerminals() {
        layout.showingChanges = showingChanges
        layout.synchronizeTerminals(model: model)
    }
    private func showChanges(_ shown: Bool) {
        layout.state.showsChanges = shown
        if !shown, let id = layout.state.selectedSessionID { selectSession(id) }
    }

    // MARK: Checkouts

    private func inventory(for folder: ProjectFolder) -> RepositoryInventory? {
        projectModel.slice.inventories?.observation(for: folder.canonicalPath)
    }
    /// Whether the folder's checkouts are known yet. A folder that has not been
    /// scanned shows as loading rather than as an empty repository; offline, a
    /// missing observation cannot resolve, so it is reported as a failure.
    private func readiness(for folder: ProjectFolder) -> InventoryReadiness {
        let readiness = InventoryReadiness.of(folderPath: folder.canonicalPath, inventories: projectModel.slice.inventories)
        return readiness.isPending && !online ? .failed("Git inventory is unavailable while the background service is offline") : readiness
    }
    private func refreshInventory() { model.perform { _ = try await model.call("refreshWorktrees") } }
    private func checkouts(for folder: ProjectFolder, project: Project) -> [CheckoutRow] {
        guard let pendingWorktree else { return projectModel.checkouts(for: folder, project: project, inventory: inventory(for: folder)) }
        return CheckoutRows.rows(folder: folder, project: project, records: worktreeRecords, inventory: inventory(for: folder), sessions: allSessions, notes: projectModel.slice.checkoutNotes, pending: pendingWorktree, canonicalize: projectModel.canonical)
    }
    private func checkout(folder: ProjectFolder, path: String, project: Project) -> CheckoutRow {
        checkouts(for: folder, project: project).first { projectModel.canonical($0.path) == projectModel.canonical(path) }
            ?? CheckoutRow(folderID: folder.id, path: path, branch: "", availability: .missing, worktreeID: nil, isMain: false, managed: false, sessions: sessions(in: folder, path: path))
    }
    private func sessions(in folder: ProjectFolder, path: String) -> [Session] {
        WorktreeSessions.sessions(allSessions, folder: folder, path: path, worktrees: worktreeRecords, canonicalize: projectModel.canonical)
    }
    /// The checkout a session runs in: its worktree record path, else its working directory.
    private func checkout(of session: Session) -> (folderID: UUID?, path: String?) {
        guard let folder = project?.folders.first(where: { $0.id == session.folderID && $0.registered }) else { return (nil, nil) }
        let path = worktreeRecords.first { $0.id == session.worktreeID }?.path ?? session.launch.workingDirectory
        return (folder.id, path)
    }
    /// Worktrees the user hid. The main checkout always stays under its repository.
    private func isHidden(_ row: CheckoutRow) -> Bool { !row.isMain && isHidden(path: row.path) }
    private func isHidden(path: String) -> Bool { layout.state.hiddenWorktreePaths.contains(projectModel.canonical(path)) }
    private func setHidden(_ row: CheckoutRow, _ hidden: Bool) {
        let path = projectModel.canonical(row.path)
        layout.state.hiddenWorktreePaths.removeAll { $0 == path }
        if hidden { layout.state.hiddenWorktreePaths.append(path) }
        if hidden, layout.selectedWorktreePath.map({ projectModel.canonical($0) == path }) == true { hiddenSectionExpanded = true }
    }
    /// Hidden checkouts across the project's repositories, in repository order.
    private func hiddenCheckouts(_ project: Project) -> [(folder: ProjectFolder, row: CheckoutRow)] {
        guard !layout.state.hiddenWorktreePaths.isEmpty else { return [] }
        return project.folders.filter(\.registered).flatMap { folder in
            readiness(for: folder).isPending ? [] : checkouts(for: folder, project: project).filter { isHidden($0) && passesAgentFilter($0, folder: folder) && passesTextFilter($0, folder: folder) }.map { (folder: folder, row: $0) }
        }
    }
    /// Checkouts listed under their repository: hidden worktrees move to the
    /// Hidden section, the active-agents filter drops idle checkouts, and the
    /// text filter drops checkouts it does not match.
    private func listedCheckouts(for folder: ProjectFolder, project: Project) -> [CheckoutRow] {
        checkouts(for: folder, project: project).filter { !isHidden($0) && passesAgentFilter($0, folder: folder) && passesTextFilter($0, folder: folder) }
    }
    /// The Repositories filter's words; `nil` while the field is blank.
    private var repositoryQuery: [String]? { SidebarFilter.query(layout.repositorySearch) }
    /// A checkout matches by its repository's name, its branch, or its worktree folder,
    /// so a repository whose name matches keeps all of its checkouts.
    private func passesTextFilter(_ row: CheckoutRow, folder: ProjectFolder) -> Bool {
        guard let query = repositoryQuery else { return true }
        return SidebarFilter.matches(query, folder.name, row.branch, URL(fileURLWithPath: row.path).lastPathComponent)
    }
    /// While the text filter is on, every repository and group shows its matches
    /// expanded; the user's collapsed state returns when the field is cleared.
    private func isCollapsed(_ id: UUID) -> Bool { repositoryQuery == nil && collapsedRepositories.contains(id) }
    private func expansion(_ id: UUID) -> Binding<Bool> {
        Binding(get: { !isCollapsed(id) }, set: { if $0 { collapsedRepositories.remove(id) } else { collapsedRepositories.insert(id) } })
    }
    /// Whether the text filter keeps a repository: its name matches, or a
    /// checkout listed under it does. The active-agents filter applies separately,
    /// so a selected repository it keeps is not dropped for having only idle matches.
    /// A repository still loading its inventory has no checkouts to match yet.
    private func textFilterLists(_ folder: ProjectFolder, project: Project) -> Bool {
        guard let query = repositoryQuery, !SidebarFilter.matches(query, folder.name) else { return true }
        return !readiness(for: folder).isPending && checkouts(for: folder, project: project).contains { !isHidden($0) && passesTextFilter($0, folder: folder) }
    }
    /// Whether the text filter shows a checkout's row, or the repository's row when `path` is nil.
    private func textFilterShows(folderID: UUID, path: String?) -> Bool {
        guard repositoryQuery != nil else { return true }
        guard let project, let folder = project.folders.first(where: { $0.id == folderID && $0.registered }) else { return false }
        // Hidden worktrees list in the Hidden section, whether or not their repository is listed.
        if let path, isHidden(path: path) {
            return !readiness(for: folder).isPending && passesTextFilter(checkout(folder: folder, path: path, project: project), folder: folder)
        }
        guard textFilterLists(folder, project: project) else { return false }
        guard let path else { return true }
        return !readiness(for: folder).isPending && passesTextFilter(checkout(folder: folder, path: path, project: project), folder: folder)
    }
    /// With the active-agents filter on, a checkout stays listed while a live
    /// agent runs in it or while it is selected; open shells alone do not count.
    private func passesAgentFilter(_ row: CheckoutRow, folder: ProjectFolder) -> Bool {
        guard layout.state.showsOnlyActiveAgents else { return true }
        let selected = layout.selectedFolderID == folder.id && layout.selectedWorktreePath.map { projectModel.canonical($0) == projectModel.canonical(row.path) } == true
        return selected || !WorktreeSessions.liveAgents(sessions(in: folder, path: row.path)).isEmpty
    }
    /// Registered repositories the sidebar lists. With the active-agents filter
    /// on, only those with a listed checkout, or that are selected, remain; a
    /// repository still loading its inventory counts its live agents instead.
    /// The text filter keeps a repository whose name matches, or one with a matching checkout.
    private func listedFolders(_ project: Project) -> [ProjectFolder] {
        let folders = project.folders.filter(\.registered).filter { textFilterLists($0, project: project) }
        guard layout.state.showsOnlyActiveAgents else { return folders }
        return folders.filter { folder in
            if layout.selectedFolderID == folder.id { return true }
            if readiness(for: folder).isPending { return !WorktreeSessions.liveAgents(allSessions.filter { $0.folderID == folder.id }).isEmpty }
            return !listedCheckouts(for: folder, project: project).isEmpty
        }
    }
    /// Keeps a checkout's row on screen: its repository and group expand, or the Hidden section for a hidden worktree.
    /// A row the filter would hide clears the filter instead.
    private func expandSidebar(folderID: UUID, path: String?) {
        if !textFilterShows(folderID: folderID, path: path) { layout.repositorySearch = "" }
        expandRepository(folderID)
        if let path, isHidden(path: path) { hiddenSectionExpanded = true }
    }
    private func expandRepository(_ folderID: UUID) {
        collapsedRepositories.remove(folderID)
        project?.repositoryGroupPath(to: folderID).forEach { collapsedRepositories.remove($0) }
    }
    /// The sidebar's groups and repositories, narrowed like `listedFolders`.
    /// The active-agents and text filters drop groups left without a listed repository.
    private func listedItems(_ project: Project) -> [RepositoryLayoutItem] {
        let listed = Set(listedFolders(project).map(\.id))
        func narrowed(_ items: [RepositoryLayoutItem]) -> [RepositoryLayoutItem] {
            items.compactMap { item in
                switch item {
                case .repository(let folder): return listed.contains(folder.id) ? item : nil
                case .group(let id, let name, let items):
                    let shown = narrowed(items)
                    return shown.isEmpty && (layout.state.showsOnlyActiveAgents || repositoryQuery != nil) ? nil : .group(id: id, name: name, items: shown)
                }
            }
        }
        return narrowed(project.repositoryLayout)
    }
    private var canLaunch: Bool { online && project?.archived == false && !isSuspended }
    private func canLaunch(in checkout: CheckoutRow) -> Bool { canLaunch && checkout.availability == .available }

    // MARK: Sidebar

    private func sidebar(_ project: Project) -> some View {
        VStack(spacing: 0) {
            Picker("Sidebar", selection: $layout.state.sidebarMode) {
                Text("Repositories").tag(SidebarMode.repositories)
                Text("Sessions").tag(SidebarMode.sessions)
            }.pickerStyle(.segmented).labelsHidden().padding(12).accessibilityIdentifier("sidebar.mode")
            switch layout.state.sidebarMode {
            case .repositories: repositoriesSidebar(project)
            case .sessions: sessionsSidebar(project)
            }
            Text("Closing a window keeps agents running.").font(.caption2).foregroundStyle(.secondary).padding(12)
        }.navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 370)
    }
    private func repositoriesSidebar(_ project: Project) -> some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                List {
                    Section("Repositories") {
                        let items = listedItems(project)
                        if items.isEmpty, repositoryQuery != nil {
                            Text("No matching repositories").font(.caption).foregroundStyle(.secondary)
                        } else if items.isEmpty, layout.state.showsOnlyActiveAgents {
                            Text("No active agents").font(.caption).foregroundStyle(.secondary)
                        }
                        layoutRows(items, project: project)
                        // Also the drop target that moves an item to the end, out of any group.
                        VStack(alignment: .leading, spacing: 6) {
                            Button("Add Folder…", systemImage: "folder.badge.plus") {
                                if let path = FilePanels.directory(startingAt: addFolderStart(project)) { updateProject { $0.addFolder(ProjectFolder(path: path)) } }
                            }.buttonStyle(.plain)
                            Button("New Group…", systemImage: "rectangle.stack.badge.plus") { nameGroup(GroupNaming()) }
                                .buttonStyle(.plain).accessibilityIdentifier("sidebar.repositories.newGroup")
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            .modifier(sidebarDrop(project) { _ in .end })
                    }
                    let hidden = hiddenCheckouts(project)
                    if !hidden.isEmpty {
                        Section("Hidden", isExpanded: Binding(get: { hiddenSectionExpanded || repositoryQuery != nil }, set: { hiddenSectionExpanded = $0 })) {
                            ForEach(hidden, id: \.row.id) { entry in
                                checkoutRow(entry.row, folder: entry.folder, project: project, showsRepository: project.folders.filter(\.registered).count > 1)
                            }
                        }.accessibilityIdentifier("sidebar.hidden")
                    }
                }.listStyle(.sidebar)
                    .task(id: sidebarReveal?.id) {
                        guard let reveal = sidebarReveal else { return }
                        // Let the newly inserted row and expanded repository lay out.
                        await Task.yield()
                        guard !Task.isCancelled, sidebarReveal?.id == reveal.id else { return }
                        proxy.scrollTo(reveal.row, anchor: .center)
                    }
            }
            VStack(alignment: .leading, spacing: 8) {
                TextField("Filter repositories", text: $layout.repositorySearch).textFieldStyle(.roundedBorder).focused($repositorySearchFocused)
                    .help("Match repository names, branches and worktree folders. Return selects the first match; Escape clears.")
                    .onSubmit(selectFirstFilteredCheckout)
                    .onExitCommand { layout.repositorySearch = "" }
                    .accessibilityIdentifier("sidebar.repositories.filter")
                Toggle("Show only active agents", isOn: $layout.state.showsOnlyActiveAgents).toggleStyle(.checkbox).font(.caption)
                    .help("List only checkouts with a live agent session; open shells alone do not count")
                    .accessibilityIdentifier("sidebar.repositories.activeAgentsOnly")
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.top, 8)
        }
        .alert(groupNaming?.groupID == nil ? "New Group" : "Rename Group", isPresented: Binding(get: { groupNaming != nil }, set: { if !$0 { groupNaming = nil } })) {
            TextField("Name", text: $groupName)
            Button(groupNaming?.groupID == nil ? "Create" : "Rename") { if let naming = groupNaming { applyGroupName(naming) }; groupNaming = nil }
                .disabled(groupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { groupNaming = nil }
        }
    }
    /// Where Add Folder opens: the selected repository's main checkout, else the project's parent folder.
    private func addFolderStart(_ project: Project) -> URL? {
        (selectedFolder?.canonicalPath ?? project.discoveryFolder).map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
    private func sessionsSidebar(_ project: Project) -> some View {
        VStack(spacing: 0) {
            Picker("Agent group", selection: $layout.state.selectedGroupID) {
                Text("All Groups").tag(UUID?.none)
                ForEach(project.groups.filter { !$0.archived || $0.id == layout.state.selectedGroupID }) { group in Text(group.name).tag(Optional(group.id)) }
            }.padding(.horizontal, 12).padding(.bottom, 8)
            List {
                if sessions.contains(where: \.needsAttention) {
                    Section("Needs Attention") {
                        ForEach(sessions.filter(\.needsAttention)) { session in sessionRow(session, project: project) }
                    }
                }
                Section {
                    if sessions.isEmpty { Text(allSessions.isEmpty ? "No sessions yet" : "No sessions match").font(.caption).foregroundStyle(.secondary) }
                    ForEach(sessions) { session in sessionRow(session, project: project) }
                } header: {
                    HStack {
                        Text("Sessions")
                        Spacer()
                        let finished = WorktreeSessions.finished(sessions)
                        if !finished.isEmpty {
                            Button("Clear Finished") { clearingFinished = finished }
                                .buttonStyle(.link).font(.caption).disabled(!online)
                                .help("Delete the \(finished.count) finished session\(finished.count == 1 ? "" : "s") in this list")
                                .accessibilityIdentifier("sidebar.sessions.clearFinished")
                        }
                    }
                }
            }.listStyle(.sidebar)
            VStack(alignment: .leading, spacing: 8) {
                TextField("Filter sessions", text: $layout.search).textFieldStyle(.roundedBorder).focused($searchFocused)
                    .accessibilityIdentifier("sidebar.sessions.filter")
                Toggle("Show terminal sessions", isOn: $layout.state.showsTerminalSessions).toggleStyle(.checkbox).font(.caption)
                    .help("Show plain shell sessions alongside agents")
                    .accessibilityIdentifier("sidebar.sessions.showTerminals")
            }.padding(.horizontal, 12).padding(.top, 8)
        }
    }
    /// Agents still running in a checkout. Green means working; the orange
    /// attention badge beside it means waiting on the user.
    @ViewBuilder private func liveBadge(_ count: Int) -> some View {
        if count > 0 {
            Text("\(count)").font(.caption2).fontWeight(.semibold).foregroundStyle(.green)
                .padding(.horizontal, 6).padding(.vertical, 1).background(.green.opacity(0.18), in: Capsule())
                .help("\(count) live agent session\(count == 1 ? "" : "s")")
                .accessibilityLabel("\(count) live agent sessions")
        }
    }
    /// Open plain shells get a quiet glyph without a count so they never read as agent work.
    @ViewBuilder private func terminalIndicator(_ count: Int) -> some View {
        if count > 0 {
            Image(systemName: "apple.terminal").font(.caption2).foregroundStyle(.secondary)
                .help("\(count) open terminal\(count == 1 ? "" : "s")")
                .accessibilityLabel("\(count) open terminals")
        }
    }
    private func checkoutSummary(_ sessions: [Session], agents: Int, terminals: Int) -> String {
        var parts: [String] = []
        if agents > 0 { parts.append("\(agents) live") }
        if terminals > 0 { parts.append("\(terminals) terminal\(terminals == 1 ? "" : "s")") }
        if !parts.isEmpty { return parts.joined(separator: " · ") }
        return sessions.isEmpty ? "No sessions" : "\(sessions.count) finished"
    }
    /// Orange: live sessions waiting on the user. The tooltip names each one and why.
    @ViewBuilder private func badge(_ sessions: [Session]) -> some View {
        let waiting = WorktreeSessions.live(sessions).filter(\.needsAttention)
        if !waiting.isEmpty {
            Text("\(waiting.count)").font(.caption2).fontWeight(.semibold).foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 1).background(.orange, in: Capsule())
                .help(waiting.map { "\($0.title): \(attentionReason($0))" }.joined(separator: "\n"))
                .accessibilityLabel("\(waiting.count) session\(waiting.count == 1 ? " needs" : "s need") attention")
        }
    }
    /// Mirrors `Session.needsAttention`.
    private func attentionReason(_ session: Session) -> String {
        var reasons: [String] = []
        if session.pendingMessages > 0 { reasons.append("\(session.pendingMessages) Chauffeur message\(session.pendingMessages == 1 ? "" : "s") not yet read by the agent") }
        switch session.state {
        case .needsAttention: reasons.append("waiting for your input")
        case .failed: reasons.append("failed")
        case .turnFinished where session.unread: reasons.append("finished a turn you haven't seen")
        default: break
        }
        return reasons.joined(separator: "; ")
    }
    private func repositoryRow(_ folder: ProjectFolder, project: Project) -> some View {
        let rows = checkouts(for: folder, project: project)
        let overviewSelected = layout.selectedFolderID == folder.id && layout.selectedWorktreePath == nil
        let readiness = readiness(for: folder)
        let isRepository = readiness != .notRepository
        return DisclosureGroup(isExpanded: expansion(folder.id)) {
            if readiness.isPending {
                inventoryPendingRow(folder)
            } else {
                ForEach(listedCheckouts(for: folder, project: project)) { row in checkoutRow(row, folder: folder, project: project) }
                inventoryStatusRow(readiness, folder: folder)
            }
            if isRepository {
                Button("New Worktree & Session…", systemImage: "plus") { showLaunch(folderID: folder.id, newWorktree: true) }
                    .buttonStyle(.plain).font(.caption).disabled(!canLaunch || folder.availability != .available || readiness.isPending)
                    .accessibilityIdentifier("repository.new-worktree.\(folder.id)")
            }
        } label: {
            // The badge sits outside the button so its tooltip is not hidden by the path's.
            HStack {
                Button { selectCheckout(folderID: folder.id, path: nil) } label: {
                    Label { Text(folder.name).foregroundStyle(overviewSelected ? Color.accentColor : Color.primary) } icon: { Image(systemName: FileManager.default.isReadableFile(atPath: folder.canonicalPath) ? "folder" : "folder.badge.questionmark") }
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).help(folder.selectedPath).accessibilityIdentifier("repository.\(folder.id)")
                badge(allSessions.filter { $0.folderID == folder.id })
            }.contentShape(Rectangle())
                .onTapGesture { selectCheckout(folderID: folder.id, path: nil) }
                .onDrag { sidebarDragProvider(folder.id, project: project) }
                .modifier(sidebarDrop(project) { $0 < 0.5 || !isCollapsed(folder.id) ? .before(folder.id) : .after(folder.id) })
                .contextMenu {
                    Button("Launch Agent…") { showLaunch(folderID: folder.id) }.disabled(!canLaunch || readiness.isPending)
                    Button("Open Shell") { openShell(in: rows[0], folder: folder) }.disabled(!canLaunch(in: rows[0]) || readiness.isPending)
                    if isRepository {
                        Button("New Worktree & Session…") { showLaunch(folderID: folder.id, newWorktree: true) }
                            .disabled(!canLaunch || folder.availability != .available || readiness.isPending)
                    }
                    Divider()
                    if isRepository {
                        Button("Manage Worktrees…") { showWorktrees(folderID: folder.id) }.disabled(readiness.isPending)
                        let finished = finishedWorktrees(in: rows)
                        Button("Delete Finished Worktrees…") { deletingFinished = FinishedDeletion(rows: finished) }
                            .disabled(!online || finished.isEmpty)
                    }
                    Button("Repository Settings…") { settingsSheet = FolderSheet(id: folder.id) }
                    Button("Project Settings…") { editingProject = true }
                    Button("Reveal in Finder") { FilePanels.reveal(folder.selectedPath) }
                    Divider()
                    moveToGroupMenu(folder.id, project: project)
                }
        }.id(SidebarRowID.repository(folder.id))
    }
    /// Moves a repository or group without dragging it.
    private func moveToGroupMenu(_ id: UUID, project: Project) -> some View {
        let path = project.repositoryGroupPath(to: id)
        // A group cannot move into itself or anything it holds.
        let groups = project.repositoryGroups.filter { $0.id != id && !project.repositoryGroupPath(to: $0.id).contains(id) }
        return Menu("Move to Group") {
            if !path.isEmpty {
                Button("Top Level") { updateProject { $0.moveRepositoryItem(id, to: .end) } }
                Divider()
            }
            ForEach(groups) { group in
                Button(String(repeating: "    ", count: group.depth) + group.name) { updateProject { $0.moveRepositoryItem(id, to: .into(group.id)) } }
                    .disabled(group.id == path.last)
            }
            if !groups.isEmpty { Divider() }
            Button("New Group…") { nameGroup(GroupNaming(itemID: id)) }
        }
    }
    /// Repositories and groups, nesting groups' contents. Type-erased because groups recurse.
    private func layoutRows(_ items: [RepositoryLayoutItem], project: Project) -> AnyView {
        AnyView(ForEach(items) { item in
            switch item {
            case .repository(let folder): repositoryRow(folder, project: project)
            case .group(let id, let name, let items): groupRow(id: id, name: name, items: items, project: project)
            }
        })
    }
    private func groupRow(id: UUID, name: String, items: [RepositoryLayoutItem], project: Project) -> some View {
        let expanded = expansion(id)
        return DisclosureGroup(isExpanded: expanded) {
            if items.isEmpty {
                Text("Drag repositories here").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    .modifier(sidebarDrop(project) { _ in .into(id) })
            }
            layoutRows(items, project: project)
        } label: {
            Label { Text(name).fontWeight(.medium) } icon: { Image(systemName: "rectangle.stack").foregroundStyle(.secondary) }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                .accessibilityIdentifier("repository.group.\(id)")
                .onTapGesture { expanded.wrappedValue.toggle() }
                .onDrag { sidebarDragProvider(id, project: project) }
                // The edges place the item beside the group; the middle files it inside.
                .modifier(sidebarDrop(project) { fraction in
                    if fraction < 0.3 { return .before(id) }
                    if fraction > 0.7 && !expanded.wrappedValue { return .after(id) }
                    return .into(id)
                })
                .contextMenu {
                    Button("New Group Inside…") { nameGroup(GroupNaming(parentID: id)) }
                    Button("Rename Group…") { nameGroup(GroupNaming(groupID: id), name: name) }
                    Divider()
                    moveToGroupMenu(id, project: project)
                    Button("Remove Group") { updateProject { $0.removeRepositoryGroup(id) } }
                        .help("Removes the group; what it holds stays in its place")
                }
        }.id(SidebarRowID.group(id))
    }
    /// Applies a change to the project as stored now and saves it under that
    /// version, so an action from a stale view cannot overwrite newer edits.
    private func updateProject(_ change: (inout Project) -> Void) {
        guard let stored = model.snapshot.store.projects.first(where: { $0.value.id == projectID }) else { return }
        var changed = stored.value
        change(&changed)
        guard changed != stored.value else { return }
        model.perform { try await model.saveProject(changed, version: stored.version) }
    }
    private func nameGroup(_ naming: GroupNaming, name: String = "") {
        groupName = name
        groupNaming = naming
    }
    private func applyGroupName(_ naming: GroupNaming) {
        updateProject { project in
            if let id = naming.groupID { project.renameRepositoryGroup(id, to: groupName); return }
            guard let itemID = naming.itemID else { project.addRepositoryGroup(named: groupName, in: naming.parentID); return }
            // The new group takes the item's place, then holds it.
            let id = project.addRepositoryGroup(named: groupName, in: project.repositoryGroupPath(to: itemID).last)
            project.moveRepositoryItem(id, to: .before(itemID))
            project.moveRepositoryItem(itemID, to: .into(id))
        }
    }
    private static let sidebarDragPrefix = "chauffeur-sidebar:"
    private func sidebarDragProvider(_ id: UUID, project: Project) -> NSItemProvider {
        draggedSidebarItem = id
        let payload = Data("\(Self.sidebarDragPrefix)\(project.id):\(id)".utf8)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(for: .chauffeurSidebarItem, visibility: .ownProcess) { completion in
            completion(payload, nil)
            return nil
        }
        return provider
    }
    private func sidebarDrop(_ project: Project, destination: @escaping (CGFloat) -> RepositoryDestination) -> SidebarDropModifier {
        let dragged = draggedSidebarItem
        return SidebarDropModifier(destination: destination, dragging: dragged != nil) { destination in
            guard let dragged else { return false }
            switch destination {
            case .before(let target), .after(let target), .into(let target):
                return target != dragged && !project.repositoryGroupPath(to: target).contains(dragged)
            case .end: return true
            }
        } drop: { payload, destination in
            draggedSidebarItem = nil
            let prefix = "\(Self.sidebarDragPrefix)\(project.id):"
            guard payload.hasPrefix(prefix), let id = UUID(uuidString: String(payload.dropFirst(prefix.count))) else { return }
            updateProject { $0.moveRepositoryItem(id, to: destination) }
        }
    }
    private func inventoryPendingRow(_ folder: ProjectFolder) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Loading Git inventory…").font(.caption).foregroundStyle(.secondary)
        }.padding(.horizontal, 6).padding(.vertical, 4)
            .accessibilityElement(children: .combine).accessibilityIdentifier("repository.loading.\(folder.id)")
    }
    @ViewBuilder private func inventoryStatusRow(_ readiness: InventoryReadiness, folder: ProjectFolder) -> some View {
        switch readiness {
        case .failed(let message):
            VStack(alignment: .leading, spacing: 4) {
                Label(message, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary).lineLimit(3)
                Button("Retry Git Inventory", systemImage: "arrow.clockwise") { refreshInventory() }
                    .buttonStyle(.plain).font(.caption).disabled(!online)
                    .accessibilityIdentifier("repository.retry-inventory.\(folder.id)")
            }.padding(.horizontal, 6).padding(.vertical, 4)
        case .pending, .ready, .notRepository:
            EmptyView()
        }
    }
    private func checkoutRow(_ row: CheckoutRow, folder: ProjectFolder, project: Project, showsRepository: Bool = false) -> some View {
        let sessions = sessions(in: folder, path: row.path)
        let live = WorktreeSessions.liveAgents(sessions).count
        let terminals = WorktreeSessions.liveTerminals(sessions).count
        let selected = layout.selectedFolderID == folder.id && layout.selectedWorktreePath.map { projectModel.canonical($0) == projectModel.canonical(row.path) } == true
        let deleting = isDeleting(row)
        // Indicators sit outside the button: a button's own tooltip hides those of its label's subviews.
        // For the same reason the path tooltip goes on the title, subtitle and icon, not the button,
        // so the dirty and unmerged glyphs inside the label keep theirs.
        return HStack(alignment: .top, spacing: 4) {
            Button { selectCheckout(folderID: folder.id, path: row.path) } label: {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(row.title).lineLimit(1).help(row.path)
                            if row.isDirty {
                                Circle().fill(.secondary).frame(width: 6, height: 6)
                                    .help("Uncommitted changes")
                                    .accessibilityLabel("Uncommitted changes")
                                    .accessibilityIdentifier("repository.dirty.\(row.path)")
                            }
                        }
                        HStack(spacing: 4) {
                            Text((showsRepository ? "\(folder.name) · " : "") + row.kindLabel).lineLimit(1).help(row.path)
                            if let unmerged = row.unmergedDescription {
                                Text("·")
                                HStack(spacing: 3) { UnmergedCommitsGlyph(); Text("\(row.unmergedCount)") }
                                    .help(unmerged).accessibilityElement(children: .combine).accessibilityLabel(unmerged)
                                    .accessibilityIdentifier("repository.unmerged.\(row.path)")
                            }
                        }.font(.caption).foregroundStyle(.secondary)
                        if deleting { Text("Deleting…").font(.caption).foregroundStyle(.secondary) }
                        else if let status = row.statusLabel { Text(status).font(.caption).foregroundStyle(.secondary).help(row.path) }
                    }
                } icon: { Image(systemName: row.systemImage).help(row.path) }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityIdentifier(row.isMain ? "repository.main.\(folder.id)" : "repository.worktree.\(row.path)")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityValue(selected ? "Selected worktree" : "")
            HStack(spacing: 4) {
                if deleting {
                    ProgressView().controlSize(.mini).help("Deleting the worktree").accessibilityLabel("Deleting the worktree")
                } else if runningSetup.contains(row.path) {
                    ProgressView().controlSize(.mini).help("Running the setup script").accessibilityLabel("Running the setup script")
                }
                if let note = row.note {
                    // In the note card's color, so a parked checkout with a note stands out.
                    Image(systemName: "note.text").font(.caption).foregroundStyle(.yellow)
                        .help(note.text)
                        .accessibilityLabel("Has a note")
                        .accessibilityIdentifier("repository.note.\(row.path)")
                }
                terminalIndicator(terminals)
                liveBadge(live)
                badge(sessions)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(selected ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture { selectCheckout(folderID: folder.id, path: row.path) }
        .id(SidebarRowID.worktree(folder.id, row.path))
        .opacity(deleting ? 0.5 : 1)
        .disabled(deleting)
        .contextMenu { checkoutMenu(row, folder: folder) }
    }
    @ViewBuilder private func checkoutMenu(_ row: CheckoutRow, folder: ProjectFolder) -> some View {
        Button("Launch Agent…") { launchAgent(in: row, folder: folder) }.disabled(!canLaunch(in: row))
        Button("Open Shell") { openShell(in: row, folder: folder) }.disabled(!canLaunch(in: row))
        Divider()
        Button("Recent Conversations…") { recentConversationsRow = row }.disabled(!online)
        Button(row.note == nil ? "Add Note…" : "Edit Note…") { editingNote = row }.disabled(!canEditNote(row))
        if row.isRepository { Button("Manage Worktrees…") { showWorktrees(folderID: folder.id) } }
        Button("Reveal in Finder") { FilePanels.reveal(row.path) }.disabled(row.availability != .available)
        if !row.isMain {
            Divider()
            if folder.hasWorktreeSetupScript {
                Button("Run Setup Script") { runSetup(in: row, folder: folder) }
                    .disabled(!online || row.availability != .available || runningSetup.contains(row.path))
            }
            if isHidden(row) { Button("Show Worktree") { setHidden(row, false) } }
            else { Button("Hide Worktree") { setHidden(row, true) }.help("Move to the Hidden section until you work on it again") }
            Button("Delete Worktree…", role: .destructive) { prepareDeletion(row) }
                .disabled(!online || !row.liveSessions.isEmpty || isDeleting(row))
                .help(row.liveSessions.isEmpty ? "" : "Stop its live sessions first")
        }
    }
    private func sessionRow(_ session: Session, project: Project) -> some View {
        Button { selectSession(session.id) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack { Image(systemName: sessionIcon(session)); Text(session.title).lineLimit(1).fontWeight(session.id == layout.state.selectedSessionID ? .semibold : .regular) }
                Text(([repositoryName(session, project: project)].compactMap { $0 } + [presetLabel(session), project.groups.first { $0.id == session.groupID }?.name ?? "Group unavailable"]).joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let status = session.visibleStatus {
                    Text(status).font(.caption).foregroundStyle(session.needsAttention ? .orange : .secondary)
                }
            }.padding(.vertical, 3).contentShape(Rectangle())
        }.buttonStyle(.plain).help("\(session.title)\n\(session.launch.workingDirectory)\n\(session.launch.configurationPath)")
            .contextMenu {
                Button("Session Details") { selectSession(session.id); layout.detailsVisible = true }
                Button("Rename…") { beginRename(session) }.disabled(!online)
                if session.canRestartConversation { Button("Restart Session…") { restartingSession = session }.disabled(!online) }
                if session.state.isLive { Button("Stop Session…") { selectSession(session.id); layout.detailsVisible = true } }
                else if session.suspendedAt == nil { Button("Delete Finished Session…", role: .destructive) { deletingSession = session }.disabled(!online) }
            }
    }
    private func sessionIcon(_ session: Session) -> String {
        if !session.launch.preset.kind.isAgent { return "apple.terminal" }
        return session.parentID == nil ? "terminal" : "arrow.turn.down.right"
    }
    private func repositoryName(_ session: Session, project: Project) -> String? { project.folders.first { $0.id == session.folderID }?.name }
    private var clearingFinishedPresented: Binding<Bool> { Binding(get: { clearingFinished != nil }, set: { if !$0 { clearingFinished = nil } }) }
    private var clearFinishedTitle: String {
        let count = clearingFinished?.count ?? 0
        return "Clear \(count) finished session\(count == 1 ? "" : "s")?"
    }
    private func clearFinished() {
        clearingFinished?.forEach(deleteSession)
        clearingFinished = nil
    }
    private var clearFinishedMessage: String {
        let waiting = (clearingFinished ?? []).filter(\.needsAttention).count
        return "Permanently deletes these sessions and their saved terminal history."
            + (waiting > 0 ? " \(waiting) of them still need\(waiting == 1 ? "s" : "") your attention." : "")
    }
    private func presetLabel(_ session: Session) -> String { session.launch.preset.kind.isAgent ? session.launch.preset.name : "Shell" }

    // MARK: Detail

    private func header(_ project: Project) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) { Text(project.name).font(.headline); Text(model.setName(project.presetSetID)).font(.caption).foregroundStyle(.secondary) }
            if hasChangesView {
                Picker("View", selection: Binding(get: { layout.state.showsChanges }, set: { showChanges($0) })) {
                    // The sidebar has a Sessions button too; these say which one this is.
                    Text("Sessions").accessibilityLabel("Checkout sessions").tag(false)
                    Text("Changes").accessibilityLabel("Checkout changes").tag(true)
                }.pickerStyle(.segmented).labelsHidden().fixedSize().padding(.leading, 12)
                    .help("Switch between this checkout’s sessions and its commits and diffs (⇧⌘C)")
                    .accessibilityIdentifier("checkout.view")
            }
            Spacer()
            if let folder = selectedFolder {
                let row = layout.selectedWorktreePath.map { checkout(folder: folder, path: $0, project: project) }
                VStack(alignment: .trailing, spacing: 3) {
                    let path = row?.path ?? folder.canonicalPath
                    CopyableText(value: path, what: "path") { Text(path).font(.system(.caption, design: .monospaced)).lineLimit(1) }
                        .accessibilityIdentifier("checkout.header.path")
                    if let row, !row.branch.isEmpty {
                        CopyableText(value: row.branch, what: "branch") { Text(row.title).font(.caption).foregroundStyle(.secondary) }
                            .accessibilityIdentifier("checkout.header.branch")
                    } else {
                        Text(row.map { $0.isRepository ? $0.title : $0.kindLabel } ?? (readiness(for: folder) == .notRepository ? "Not a Git repository" : "\(folder.name) · all checkouts")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                let target = row ?? checkout(folder: folder, path: folder.canonicalPath, project: project)
                HStack(spacing: 8) {
                    noteButton(target)
                    Button("Launch Agent…") { launchAgent(in: target, folder: folder) }
                        .disabled(!canLaunch(in: target)).accessibilityIdentifier("checkout.launch")
                    Button("Open Shell") { openShell(in: target, folder: folder) }
                        .disabled(!canLaunch(in: target)).accessibilityIdentifier("checkout.shell")
                }.controlSize(.small)
            } else if let session = projectSession(layout.state.selectedSessionID) {
                VStack(alignment: .trailing, spacing: 3) {
                    CopyableText(value: session.launch.workingDirectory, what: "path") { Text(session.launch.workingDirectory).font(.system(.caption, design: .monospaced)).lineLimit(1) }
                        .accessibilityIdentifier("session.header.path")
                    if let tree = worktreeRecords.first(where: { $0.id == session.worktreeID }), !tree.branch.isEmpty {
                        CopyableText(value: tree.branch, what: "branch") { Text(tree.branch).font(.caption).foregroundStyle(.secondary) }
                            .accessibilityIdentifier("session.header.branch")
                    }
                }
            }
        }.padding(12)
    }
    /// Highlighted, in the note card's color, when the checkout has a note.
    @ViewBuilder private func noteButton(_ target: CheckoutRow) -> some View {
        let button = Button { editingNote = target } label: { Label(target.note == nil ? "Add Note…" : "Edit Note…", systemImage: "note.text") }
            .disabled(!canEditNote(target)).help(target.note?.text ?? "Leave a note on this checkout, such as where to resume")
            .accessibilityIdentifier("checkout.note")
        if target.note == nil { button } else { button.buttonStyle(.borderedProminent).tint(.yellow) }
    }
    @ViewBuilder private func detailArea(_ project: Project) -> some View {
        if let folder = selectedFolder {
            if let path = layout.state.selectedWorktreePath {
                let row = checkout(folder: folder, path: path, project: project)
                let sessions = openSessions(in: folder, path: path)
                let pending = layout.pendingTabs.filter { $0.folderID == folder.id && $0.path == path }
                let selectedPending = pending.first { $0.id == layout.state.selectedSessionID }
                let selectedID = selectedPending?.id ?? WorktreeSessions.selection(in: sessions, selectedID: layout.state.selectedSessionID)
                if showingChanges {
                    WorktreeChangesView(changes: layout.changesModel(folderID: folder.id, path: row.path), row: row, isWindowVisible: { layout.window?.occlusionState.contains(.visible) != false })
                        .id(row.path)
                } else {
                VStack(spacing: 0) {
                    if !sessions.isEmpty || !pending.isEmpty {
                        SessionStrip(pendingTabs: pending, selectPending: { layout.state.selectedSessionID = $0 }, sessions: sessions, project: project, keepFinishedSessions: projectModel.slice.keepFinishedSessions, close: { requestCloseTab($0) }, move: { source, target in
                            layout.state.sessionTabOrder = WorktreeSessions.movingTab(source, to: target, displayed: sessions.map(\.id), savedOrder: layout.state.sessionTabOrder)
                        }, delete: { deletingSession = $0 }, restart: { restartingSession = $0 }, rename: { beginRename($0) }, selectedID: selectedID, select: { selectSession($0.id) }, details: { selectSession($0.id); layout.detailsVisible = true }, revealPath: { FilePanels.reveal($0.launch.workingDirectory) })
                        Divider()
                    }
                    if let selectedPending {
                        VStack(spacing: 12) {
                            ProgressView()
                            Text("Starting \(selectedPending.title)…").foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                            .terminalPlaceholder(opacity: terminalOpacity)
                            .accessibilityIdentifier("terminal.launching")
                    } else if let selected = sessions.first(where: { $0.id == selectedID }) {
                        // Per-session identity so a new selection hosts its own
                        // terminal view instead of updating the previous one's.
                        TerminalPane(session: selected, controller: layout.controller(for: selected.id, scrollback: model.snapshot.settings.scrollbackLines, style: model.terminalStyle),
                                     deleteWorktree: !row.isMain && row.liveSessions.isEmpty ? { prepareDeletion(row) } : nil,
                                     deleteWorktreeDisabled: !online || isDeleting(row)).frame(minWidth: 240).id(selected.id)
                    } else {
                        checkoutEmptyState(row, folder: folder, hasFinished: !WorktreeSessions.finished(sessions).isEmpty)
                    }
                }
                }
            } else {
                repositoryOverview(folder, project: project)
            }
        } else if let selected = projectSession(layout.state.selectedSessionID) {
            // The session's folder is no longer registered; the terminal still works.
            TerminalPane(session: selected, controller: layout.controller(for: selected.id, scrollback: model.snapshot.settings.scrollbackLines, style: model.terminalStyle)).frame(minWidth: 240).id(selected.id)
        } else {
            VStack(spacing: 16) {
                ContentUnavailableView("Choose a repository or worktree", systemImage: "arrow.triangle.branch", description: Text("Select a checkout in the sidebar to see its sessions, or launch an agent using this project's agent presets."))
                Button("New Session…") { showLaunch() }.buttonStyle(.borderedProminent).disabled(!canLaunch)
            }.frame(maxWidth: .infinity, maxHeight: .infinity).terminalPlaceholder(opacity: terminalOpacity)
        }
    }
    private func checkoutEmptyState(_ row: CheckoutRow, folder: ProjectFolder, hasFinished: Bool) -> some View {
        VStack(spacing: 16) {
            ContentUnavailableView(row.finished ? "This worktree is finished" : (hasFinished ? "No live sessions on this worktree" : "No sessions on this worktree"), systemImage: "terminal",
                                   description: Text(row.finished ? "The checkout no longer exists. Its finished sessions stay available above until you delete the worktree." : "Launch an agent or open a shell in \(row.title)."))
                .fixedSize(horizontal: false, vertical: true)
            if let note = row.note {
                CheckoutNoteCallout(text: note.text, note: note, edit: canEditNote(row) ? { editingNote = row } : nil, maxTextHeight: 320).frame(maxWidth: 560)
            }
            HStack(spacing: 12) {
                if row.finished {
                    Button("Delete Worktree…", role: .destructive) { prepareDeletion(row) }.disabled(!online || !row.liveSessions.isEmpty || isDeleting(row))
                } else {
                    Button("Launch Agent…") { launchAgent(in: row, folder: folder) }.buttonStyle(.borderedProminent).disabled(!canLaunch(in: row)).accessibilityIdentifier("checkout.empty.launch")
                    Button("Open Shell") { openShell(in: row, folder: folder) }.disabled(!canLaunch(in: row)).accessibilityIdentifier("checkout.empty.shell")
                    if !row.isMain, row.liveSessions.isEmpty {
                        Button("Delete Worktree…", role: .destructive) { prepareDeletion(row) }.disabled(!online || isDeleting(row)).accessibilityIdentifier("checkout.empty.delete")
                    }
                }
                Button("Recent Conversations…") { recentConversationsRow = row }.disabled(!online).accessibilityIdentifier("checkout.empty.recentConversations")
                if row.note == nil, !row.finished {
                    Button("Add Note…") { editingNote = row }.disabled(!canEditNote(row)).accessibilityIdentifier("checkout.empty.addNote")
                }
            }
        // The fixed-height message would otherwise report a word-per-line height
        // when the window probes its minimum width, pushing the whole window's
        // content past its top and bottom edges.
        }.padding(24).frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity).terminalPlaceholder(opacity: terminalOpacity)
    }
    private func repositoryOverview(_ folder: ProjectFolder, project: Project) -> some View {
        let rows = checkouts(for: folder, project: project)
        let readiness = readiness(for: folder)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(folder.name).font(.title2)
                    Text(folder.canonicalPath).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                Button("Repository Settings…") { settingsSheet = FolderSheet(id: folder.id) }.accessibilityIdentifier("overview.settings.\(folder.id)")
                if readiness != .notRepository {
                    Button("Manage Worktrees…") { showWorktrees(folderID: folder.id) }.disabled(readiness.isPending)
                    Button("New Worktree & Session…") { showLaunch(folderID: folder.id, newWorktree: true) }.disabled(!canLaunch || folder.availability != .available || readiness.isPending)
                }
            }.padding(20)
            if readiness.isPending {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Loading Git inventory…").foregroundStyle(.secondary)
                    Text("Worktrees and branches appear when the background service finishes scanning this repository.").font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityIdentifier("overview.loading.\(folder.id)")
            } else {
            if case .failed(let message) = readiness {
                HStack {
                    Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                    Spacer()
                    Button("Retry Git Inventory") { refreshInventory() }.disabled(!online)
                }.padding(.horizontal, 20).padding(.bottom, 8)
            }
            List(rows) { row in
                let sessions = sessions(in: folder, path: row.path)
                let live = WorktreeSessions.liveAgents(sessions).count
                let terminals = WorktreeSessions.liveTerminals(sessions).count
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: row.systemImage).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.title).fontWeight(.medium)
                        Text(row.path).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                        if let status = row.statusLabel { Text(status).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    Text(checkoutSummary(sessions, agents: live, terminals: terminals)).font(.caption).foregroundStyle(.secondary)
                    badge(sessions)
                    Button("Open") { selectCheckout(folderID: folder.id, path: row.path) }.controlSize(.small)
                }.padding(.vertical, 4)
                    .contextMenu { checkoutMenu(row, folder: folder) }
                    .accessibilityIdentifier("overview.checkout.\(row.path)")
            }
            }
        }
    }

    // MARK: Actions

    private func openSessions(in folder: ProjectFolder, path: String) -> [Session] {
        WorktreeSessions.orderedTabs(sessions(in: folder, path: path).filter { session in
            !layout.closedSessionIDs.contains(session.id) && !layout.pendingTabs.contains { $0.id == session.id }
        }, savedOrder: layout.state.sessionTabOrder)
    }
    private func reconcileSelection(previousSessions: [Session] = []) {
        guard !layout.pendingTabs.contains(where: { $0.id == layout.state.selectedSessionID }) else { return }
        guard let folder = selectedFolder, let path = layout.selectedWorktreePath else { return }
        let previous = WorktreeSessions.sessions(previousSessions, folder: folder, path: path, worktrees: worktreeRecords, canonicalize: projectModel.canonical)
        let next = WorktreeSessions.selection(in: openSessions(in: folder, path: path), selectedID: layout.state.selectedSessionID, previousOrder: previous.map(\.id))
        guard next != layout.state.selectedSessionID else { return }
        if let next { selectSession(next, reveal: !layout.state.showsChanges) } else { layout.state.selectedSessionID = nil }
    }
    private var openTabs: [Session] {
        if let folder = selectedFolder, let path = layout.selectedWorktreePath { return openSessions(in: folder, path: path) }
        return projectSession(layout.state.selectedSessionID).map { [$0] } ?? []
    }
    /// Closing a tab stops its session, so confirm before ending work in
    /// progress. A shell waiting at its own prompt closes without asking.
    private func closeCurrentTab() {
        // The tab ⌘W would close is behind the Changes view, so go back to it instead.
        if showingChanges { showChanges(false); return }
        guard closingTab == nil, !checkingTab else { return }
        if let id = layout.state.selectedSessionID, layout.pendingTabs.contains(where: { $0.id == id }) {
            layout.pendingTabs.removeAll { $0.id == id }
            model.forgetSessionSelection(id)
            layout.closedSessionIDs.insert(id)
            layout.state.selectedSessionID = layout.pendingTabs.last(where: {
                $0.folderID == layout.selectedFolderID && $0.path == layout.selectedWorktreePath
            })?.id
            reconcileSelection()
            return
        }
        let tabs = openTabs
        guard !tabs.isEmpty else { layout.window?.performClose(nil); return }
        let closing = tabs[tabs.firstIndex { $0.id == layout.state.selectedSessionID } ?? 0]
        requestCloseTab(closing)
    }
    private func requestCloseTab(_ closing: Session) {
        guard closingTab == nil, !checkingTab, online else { return }
        guard closing.state.isLive else { closeTab(closing); return }
        guard !closing.launch.preset.kind.isAgent else { closingTab = TabClosure(session: closing, command: nil); return }
        checkingTab = true
        Task {
            let activity = await model.terminalActivity(closing.id)
            checkingTab = false
            if activity.idle { closeTab(closing) } else { closingTab = TabClosure(session: closing, command: activity.command) }
        }
    }
    private func closeTab(_ session: Session) {
        finishTab(session, method: "closeSession")
    }
    private func deleteSession(_ session: Session) {
        finishTab(session, method: "deleteSession")
    }
    /// The agent gets a few seconds to quit before resuming, so the call waits longer than usual.
    private func restartSession(_ session: Session) {
        model.perform { _ = try await model.call("restartSession", .object(["sessionID": .string(session.id.uuidString)]), responseTimeout: 90) }
    }
    private func finishTab(_ session: Session, method: String) {
        guard !checkingTab, online else { return }
        let tabs = openTabs
        let wasSelected = layout.state.selectedSessionID == session.id
        model.forgetSessionSelection(session.id)
        layout.closedSessionIDs.insert(session.id)
        layout.controllers.removeValue(forKey: session.id)?.detach()
        if wasSelected {
            let remaining = tabs.filter { $0.id != session.id }
            if let next = WorktreeSessions.selection(in: remaining, selectedID: session.id, previousOrder: tabs.map(\.id)) {
                selectSession(next)
            } else {
                layout.state.selectedSessionID = nil
            }
        }
        Task {
            do {
                _ = try await model.call(method, .object(["sessionID": .string(session.id.uuidString)]))
            } catch {
                layout.closedSessionIDs.remove(session.id)
                if wasSelected && layout.state.selectedSessionID == nil { selectSession(session.id) }
                tabError = "\(session.title): \(error.localizedDescription)"
            }
            try? await model.refresh()
            // Keep the tab closed after cleanup too. History remains available
            // through the session sidebar, which explicitly reopens it on selection.
        }
    }

    private func closeMessage(_ closing: TabClosure?) -> String {
        let running = closing?.command.map { "“\($0)” is running in this terminal." } ?? "This session is still running."
        return running + ((projectModel.slice.keepFinishedSessions || closing?.session.historyProtected == true)
            ? " Closing the tab stops it and keeps its history in Finished."
            : " Closing the tab stops it and permanently deletes its saved history.")
    }
    private var terminalTarget: (folder: ProjectFolder, row: CheckoutRow)? {
        guard let project, let folder = selectedFolder ?? project.folders.first(where: \.registered) else { return nil }
        return (folder, checkout(folder: folder, path: layout.selectedWorktreePath ?? folder.canonicalPath, project: project))
    }
    private func createTerminalTab() {
        guard let target = terminalTarget, canLaunch(in: target.row) else { return }
        layout.newTabPresented = false
        openShell(in: target.row, folder: target.folder)
    }
    private func createAgentTab() {
        guard canLaunch else { return }
        layout.newTabPresented = false
        showLaunch()
    }
    private var newTabPrompt: some View {
        ZStack {
            Color.black.opacity(0.2).contentShape(Rectangle()).onTapGesture { layout.newTabPresented = false }
            VStack(alignment: .leading, spacing: 16) {
                Text("New Tab").font(.headline)
                Button(action: createTerminalTab) {
                    HStack { Label("Terminal", systemImage: "terminal"); Spacer(); Text("T").foregroundStyle(.secondary) }
                }.disabled(terminalTarget.map { !canLaunch(in: $0.row) } ?? true)
                    .accessibilityIdentifier("new-tab.terminal")
                Button(action: createAgentTab) {
                    HStack { Label("Agent…", systemImage: "sparkles"); Spacer(); Text("A").foregroundStyle(.secondary) }
                }.disabled(!canLaunch).accessibilityIdentifier("new-tab.agent")
                Button("Cancel") { layout.newTabPresented = false }.font(.caption)
            }.buttonStyle(.plain).padding(20).frame(width: 280)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)).shadow(radius: 20)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("new-tab.prompt")
        }
    }
    /// Handle the chord before the terminal or the native Close Window shortcut.
    /// The prompt state changes synchronously so a fast second key is not lost.
    private func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if layout.newTabPresented {
            if event.keyCode == 53 || (modifiers == .command && key == "w") {
                layout.newTabPresented = false
            } else if !event.isARepeat && (modifiers.isEmpty || modifiers == .command) {
                if key == "t" { createTerminalTab() }
                if key == "a" { createAgentTab() }
            }
            // Keep prompt keystrokes out of the underlying terminal; allow Quit.
            return !(modifiers == .command && key == "q")
        }
        if event.keyCode == 48 && (modifiers == .control || modifiers == [.control, .shift]) {
            cycle(modifiers.contains(.shift) ? -1 : 1)
            return true
        }
        if modifiers == [.control, .command], event.keyCode == 123 || event.keyCode == 124 {
            model.navigateSessionHistory(event.keyCode == 123 ? -1 : 1)
            return true
        }
        guard modifiers == .command else { return false }
        if key == "w" {
            if !event.isARepeat { closeCurrentTab() }
            return true
        }
        if key == "t" {
            if !event.isARepeat && canLaunch { layout.newTabPresented = true }
            return true
        }
        return false
    }

    private func selectCheckout(folderID: UUID, path: String?) {
        guard let project, let folder = project.folders.first(where: { $0.id == folderID && $0.registered }) else { return }
        expandSidebar(folderID: folderID, path: path)
        let remembered = path.flatMap { layout.state.lastSelectedSessionByCheckout[projectModel.canonical($0)] }
        layout.selectCheckout(folderID: folderID, path: path, sessions: path.map { openSessions(in: folder, path: $0) } ?? [], remembered: remembered)
        if !showingChanges, let id = layout.state.selectedSessionID { markRead(id) }
    }
    private func selectSession(_ id: UUID, reveal: Bool = true) {
        guard let session = projectSession(id), session.projectID == projectID else { return }
        let location = checkout(of: session)
        layout.selectSession(id, folderID: location.folderID, path: location.path, reveal: reveal)
        if let path = location.path { layout.state.lastSelectedSessionByCheckout[projectModel.canonical(path)] = id }
        if layout.state.sidebarMode == .sessions, let group = layout.state.selectedGroupID, group != session.groupID { layout.state.selectedGroupID = nil }
        if let folderID = location.folderID {
            expandSidebar(folderID: folderID, path: location.path)
            sidebarReveal = SidebarReveal(row: location.path.map { .worktree(folderID, $0) } ?? .repository(folderID))
        }
        if !showingChanges { markRead(id) }
    }
    private func beginRename(_ session: Session) {
        renameTitle = session.title
        renamingSession = session
    }
    private func renameSession(_ session: Session, to title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title != session.title else { return }
        model.perform { _ = try await model.call("renameSession", .object(["sessionID": .string(session.id.uuidString), "title": .string(title)])) }
    }
    private func markRead(_ id: UUID) {
        guard projectSession(id)?.unread == true else { return }
        model.perform { _ = try await model.call("markRead", .object(["sessionID": .string(id.uuidString)])) }
    }
    private func revealCreatedWorktree(_ tree: Worktree) {
        guard tree.projectID == projectID, tree.registered else { return }
        pendingWorktree = worktreeRecords.contains { $0.id == tree.id } ? nil : tree
        layout.state.sidebarMode = .repositories
        layout.state.sidebarVisible = true
        selectCheckout(folderID: tree.folderID, path: tree.path)
        sidebarReveal = SidebarReveal(row: .worktree(tree.folderID, tree.path))
    }
    private func showWorktrees(folderID: UUID?) {
        worktreeSheet = WorktreeSheet(folderID: folderID)
    }
    private func runSetup(in row: CheckoutRow, folder: ProjectFolder) {
        guard let project, runningSetup.insert(row.path).inserted else { return }
        let runID = UUID()
        model.watchSetupRun(runID)
        model.perform {
            defer { runningSetup.remove(row.path) }
            _ = try await model.call("runWorktreeSetup", .object(["projectID": .string(project.id.uuidString), "folderID": .string(folder.id.uuidString), "path": .string(row.path), "runID": .string(runID.uuidString)]), responseTimeout: AppModel.worktreeSetupResponseTimeout)
        }
    }
    private func showLaunch(folderID: UUID? = nil, worktreeID: UUID? = nil, newWorktree: Bool = false) {
        guard !isSuspended else { return }
        if folderID == nil, !newWorktree, let folder = selectedFolder, let project {
            let row = checkout(folder: folder, path: layout.selectedWorktreePath ?? folder.canonicalPath, project: project)
            // The selected checkout may be a Git worktree Chauffeur has not recorded yet.
            if canLaunch(in: row) { launchAgent(in: row, folder: folder); return }
            // A finished or missing checkout cannot host a session; offer the
            // repository instead of doing nothing.
            guard canLaunch else { return }
            launchSheet = LaunchSheet(folderID: folder.id, worktreeID: nil, newWorktree: false)
            return
        }
        launchSheet = LaunchSheet(folderID: folderID ?? selectedFolder?.id, worktreeID: worktreeID, newWorktree: newWorktree)
    }
    /// Opens the launch sheet for a checkout, recording the worktree first if needed.
    private func launchAgent(in row: CheckoutRow, folder: ProjectFolder) {
        guard let project, canLaunch(in: row) else { return }
        model.perform {
            let worktreeID = try await model.worktreeID(for: row, project: project)
            launchSheet = LaunchSheet(folderID: folder.id, worktreeID: worktreeID, newWorktree: false)
        }
    }
    private func openShell(in row: CheckoutRow, folder: ProjectFolder) {
        guard let project, canLaunch(in: row) else { return }
        let pending = PendingTerminalTab(folderID: folder.id, path: row.path, title: "Shell · \(row.branch.isEmpty ? folder.name : row.branch)")
        layout.pendingTabs.append(pending)
        layout.selectSession(pending.id, folderID: folder.id, path: row.path)
        expandRepository(folder.id)
        model.perform {
            do {
                let worktreeID = try await model.worktreeID(for: row, project: project)
                let session = try await model.launchShell(project: project, folder: folder, worktreeID: worktreeID, branch: row.branch, sessionID: pending.id)
                // A loading tab can be closed before launch returns.
                guard layout.pendingTabs.contains(where: { $0.id == pending.id }) else {
                    layout.closedSessionIDs.insert(session.id)
                    do {
                        _ = try await model.call("closeSession", .object(["sessionID": .string(session.id.uuidString)]))
                    } catch {
                        layout.closedSessionIDs.remove(session.id)
                        throw error
                    }
                    return
                }
                let stillSelected = layout.state.selectedSessionID == pending.id
                layout.pendingTabs.removeAll { $0.id == pending.id }
                if stillSelected {
                    layout.selectSession(session.id, folderID: folder.id, path: row.path, reveal: !layout.state.showsChanges)
                    layout.state.lastSelectedSessionByCheckout[projectModel.canonical(row.path)] = session.id
                }
            } catch {
                layout.pendingTabs.removeAll { $0.id == pending.id }
                if layout.state.selectedSessionID == pending.id {
                    layout.state.selectedSessionID = nil
                    reconcileSelection()
                }
                throw error
            }
        }
    }

    /// A note belongs to a checkout that still exists; the service resolves it through the Git inventory.
    private func canEditNote(_ row: CheckoutRow) -> Bool { online && row.availability == .available && !isDeleting(row) }
    private func isDeleting(_ row: CheckoutRow) -> Bool { deletingWorktrees.contains(projectModel.canonical(row.path)) }
    private func prepareDeletion(_ row: CheckoutRow) {
        guard let project, !checkingDeletion, !isDeleting(row) else { return }
        checkingDeletion = true
        model.perform {
            defer { checkingDeletion = false }
            let preview = try await model.call("previewWorktreeDeletion", .object(["projectID": .string(project.id.uuidString), "folderID": .string(row.folderID.uuidString), "path": .string(row.path)]))
            deletionPreview = try preview.decode(WorktreeDeletionPreview.self)
            deletingCheckout = row
        }
    }
    private func deleteWorktree(_ row: CheckoutRow, branch: WorktreeDeletionSheet.BranchChoice) {
        guard let project else { return }
        let discardChanges = deletionPreview.requiresDiscard
        let path = projectModel.canonical(row.path)
        guard deletingWorktrees.insert(path).inserted else { return }
        model.perform {
            defer { deletingWorktrees.remove(path) }
            _ = try await model.call("deleteWorktree", .object(["projectID": .string(project.id.uuidString), "folderID": .string(row.folderID.uuidString), "path": .string(row.path), "discardChanges": .bool(discardChanges), "keepBranch": .bool(branch.keep), "forceDeleteBranch": .bool(branch.force)]), responseTimeout: 300)
            // Pick up the shortened inventory before the row stops showing its progress.
            try await model.refresh()
            setHidden(row, false)
            layout.state.lastSelectedSessionByCheckout[path] = nil
            if layout.selectedWorktreePath.map({ projectModel.canonical($0) == projectModel.canonical(row.path) }) == true {
                layout.selectCheckout(folderID: row.folderID, path: nil, sessions: [])
            }
        }
    }
    /// Finished worktrees of a repository, hidden ones included, that are not already being deleted.
    private func finishedWorktrees(in rows: [CheckoutRow]) -> [CheckoutRow] {
        CheckoutRows.finished(rows).filter { !isDeleting($0) }
    }
    private func deleteFinishedWorktrees(_ rows: [CheckoutRow]) {
        guard let project else { return }
        var claimed: [CheckoutRow] = []
        for row in rows where deletingWorktrees.insert(projectModel.canonical(row.path)).inserted { claimed.append(row) }
        guard !claimed.isEmpty else { return }
        model.perform {
            defer { for row in claimed { deletingWorktrees.remove(projectModel.canonical(row.path)) } }
            var failure: Error?
            do {
                try await model.deleteFinishedWorktrees(claimed, projectID: project.id) { row in
                    let path = projectModel.canonical(row.path)
                    setHidden(row, false)
                    layout.state.lastSelectedSessionByCheckout[path] = nil
                    if layout.selectedWorktreePath.map({ projectModel.canonical($0) == path }) == true {
                        layout.selectCheckout(folderID: row.folderID, path: nil, sessions: [])
                    }
                }
            } catch { failure = error }
            // Pick up the shortened inventory before the rows stop showing their progress.
            try? await model.refresh()
            if let failure { throw failure }
        }
    }
    private func cycle(_ offset: Int) {
        let ordered: [Session]
        if let folder = selectedFolder, let path = layout.selectedWorktreePath { ordered = openSessions(in: folder, path: path) }
        else { ordered = allSessions.filter { !layout.closedSessionIDs.contains($0.id) } }
        guard !ordered.isEmpty else { return }
        let current = ordered.firstIndex { $0.id == layout.state.selectedSessionID } ?? -offset.signum()
        selectSession(ordered[((current + offset) % ordered.count + ordered.count) % ordered.count].id)
    }
    /// The sidebar rows ⌘↑/⌘↓ moves through in Repositories mode: every
    /// listed repository outside a collapsed group, followed by its listed
    /// checkouts unless it is collapsed, then the Hidden section's worktrees
    /// when it is expanded.
    private func sidebarRows(_ project: Project) -> [(folderID: UUID, path: String?)] {
        func visible(_ items: [RepositoryLayoutItem]) -> [ProjectFolder] {
            items.flatMap { item -> [ProjectFolder] in
                switch item {
                case .repository(let folder): [folder]
                case .group(let id, _, let items): isCollapsed(id) ? [] : visible(items)
                }
            }
        }
        let folders = visible(listedItems(project))
        let repositories = folders.flatMap { folder -> [(folderID: UUID, path: String?)] in
            let repository = [(folderID: folder.id, path: String?.none)]
            // A repository still loading shows a loading row, not its checkouts.
            guard !isCollapsed(folder.id), !readiness(for: folder).isPending else { return repository }
            return repository + listedCheckouts(for: folder, project: project).map { (folderID: folder.id, path: String?($0.path)) }
        }
        guard hiddenSectionExpanded || repositoryQuery != nil else { return repositories }
        return repositories + hiddenCheckouts(project).map { (folderID: $0.folder.id, path: String?($0.row.path)) }
    }
    /// Return in the Repositories filter: the first listed checkout, else the first repository.
    private func selectFirstFilteredCheckout() {
        guard let project, repositoryQuery != nil else { return }
        let rows = sidebarRows(project)
        guard let first = rows.first(where: { $0.path != nil }) ?? rows.first else { return }
        selectCheckout(folderID: first.folderID, path: first.path)
    }
    /// Moves the sidebar selection without leaving the terminal: the selected
    /// checkout or session changes and its terminal takes the keyboard.
    private func navigateSidebar(_ offset: Int) {
        guard let project else { return }
        layout.state.sidebarVisible = true
        if layout.state.sidebarMode == .sessions {
            let ordered = sessions
            guard !ordered.isEmpty else { return }
            let current = ordered.firstIndex { $0.id == layout.state.selectedSessionID } ?? -offset.signum()
            selectSession(ordered[((current + offset) % ordered.count + ordered.count) % ordered.count].id)
            return
        }
        let rows = sidebarRows(project)
        guard !rows.isEmpty else { return }
        let selected = layout.selectedWorktreePath.map { projectModel.canonical($0) }
        let current = rows.firstIndex { $0.folderID == layout.selectedFolderID && $0.path.map { projectModel.canonical($0) } == selected } ?? -offset.signum()
        let row = rows[((current + offset) % rows.count + rows.count) % rows.count]
        selectCheckout(folderID: row.folderID, path: row.path)
        sidebarReveal = SidebarReveal(row: row.path.map { .worktree(row.folderID, $0) } ?? .repository(row.folderID))
    }
    private func nextAttention() {
        let attention = (layout.state.sidebarMode == .sessions ? sessions : allSessions).filter(\.needsAttention)
        guard !attention.isEmpty else { return }
        let next = attention.firstIndex { $0.id == layout.state.selectedSessionID }.map { ($0 + 1) % attention.count } ?? 0
        selectSession(attention[next].id)
    }

    // MARK: Lifecycle

    private func restore() {
        guard online, !layout.loaded, let project else { return }
        layout.loaded = true
        #if DEBUG
        NativeProbe.layouts[projectID] = layout
        NativeProbe.openProject = { id in openWindow(id: "project", value: id) }
        if QuickSessionProbe.enabled {
            QuickSessionProbe.openSheet[projectID] = { folderID in showLaunch(folderID: folderID, newWorktree: true) }
            QuickSessionProbe.openWorktrees[projectID] = { folderID in showWorktrees(folderID: folderID) }
        }
        #endif
        if let saved = model.snapshot.store.windows.first(where: { $0.value.id == projectID })?.value {
            layout.state = saved
            // Forget closed tabs of deleted sessions, once the session list is known.
            layout.closedSessionIDs = Set(online ? saved.closedSessionTabs.filter { projectSession($0) != nil } : saved.closedSessionTabs)
        }
        model.beginWindowEditing(projectID)
        // Tabs and split panes are gone; a legacy record keeps its selected session.
        layout.state.tabs = []; layout.state.splitSessionID = nil
        if let id = layout.state.selectedSessionID, projectSession(id)?.projectID != projectID { layout.state.selectedSessionID = nil }
        if let folderID = layout.state.selectedFolderID, !project.folders.contains(where: { $0.id == folderID && $0.registered }) {
            layout.state.selectedFolderID = nil; layout.state.selectedWorktreePath = nil
        }
        if layout.state.selectedFolderID == nil, let session = projectSession(layout.state.selectedSessionID) {
            let location = checkout(of: session)
            layout.state.selectedFolderID = location.folderID; layout.state.selectedWorktreePath = location.path
        }
        if let folderID = layout.state.selectedFolderID { expandRepository(folderID) }
        reconcileSelection()
        layout.state.wasOpen = true; model.projectOpened(projectID); saveLayout()
        synchronizeTerminals()
        consumeSessionRoute()
        consumeProjectRoute()
    }
    private func consumeProjectRoute() {
        guard layout.loaded, online, let navigation = model.pendingProjectRoute,
              navigation.match.projectID == projectID else { return }
        layout.state.sidebarMode = .repositories
        layout.state.sidebarVisible = true
        // A folder route names a checkout: the matched worktree, else the main
        // checkout. Its current session stays selected when it runs there.
        if let project, let folder = project.folders.first(where: { $0.id == navigation.match.folderID && $0.registered }) {
            let requested = projectModel.canonical(navigation.match.path)
            let path = checkouts(for: folder, project: project).first { projectModel.canonical($0.path) == requested }?.path ?? folder.canonicalPath
            selectCheckout(folderID: folder.id, path: path)
            sidebarReveal = SidebarReveal(row: .worktree(folder.id, path))
        }
        model.pendingProjectRoute = nil
        dismissWindow(id: "welcome")
        layout.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    private func consumeSessionRoute() {
        guard layout.loaded, online, let navigation = model.pendingSessionRoute,
              navigation.route.projectID == projectID,
              let session = projectSession(navigation.route.sessionID), session.projectID == projectID else { return }
        layout.search = ""
        layout.state.sidebarVisible = true
        selectSession(session.id)
        model.pendingSessionRoute = nil
        // Handoff: take the terminal even when this window already shows it, having lost it to the phone.
        if navigation.takeControl, session.state.isLive {
            let controller = layout.controller(for: session.id, scrollback: model.snapshot.settings.scrollbackLines, style: model.terminalStyle)
            controller.detach(); controller.attach(socketPath: model.socketPath, takeControl: true)
        }
        dismissWindow(id: "welcome")
        layout.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        model.recordSessionSelection(session.id)
    }
    private func saveLayout() { if layout.loaded { model.saveWindow(layout.state) } }
}

/// Cards for every session in the selected checkout. Live sessions come first;
/// finished ones stay behind a disclosure so history remains reachable.
private struct SessionStrip: View {
    var pendingTabs: [PendingTerminalTab] = []
    var selectPending: (UUID) -> Void = { _ in }
    let sessions: [Session]
    let project: Project
    let keepFinishedSessions: Bool
    let close: (Session) -> Void
    let move: (UUID, UUID) -> Void
    let delete: (Session) -> Void
    let restart: (Session) -> Void
    let rename: (Session) -> Void
    let selectedID: UUID?
    let select: (Session) -> Void
    let details: (Session) -> Void
    let revealPath: (Session) -> Void
    @State private var showFinished = false
    @State private var hoveredCloseID: UUID?
    @State private var hoveredID: UUID?
    @State private var dropTargetID: UUID?
    private var live: [Session] { WorktreeSessions.live(sessions) }
    /// Failed or unread sessions stay visible; other finished ones collapse.
    private var visible: [Session] { sessions.filter { !keepFinishedSessions || $0.state.isLive || $0.needsAttention } }
    private var finished: [Session] { keepFinishedSessions ? WorktreeSessions.finished(sessions).filter { !$0.needsAttention } : [] }
    var body: some View {
        HStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(visible) { card($0).id($0.id).opacity($0.state.isLive ? 1 : 0.85) }
                        ForEach(pendingTabs) { tab in
                            Button { selectPending(tab.id) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(tab.title).fontWeight(.medium).lineLimit(1)
                                    HStack { ProgressView().controlSize(.small).accessibilityHidden(true); Text("Starting…").font(.caption).foregroundStyle(.secondary) }
                                }.frame(minWidth: 120, maxWidth: 220, alignment: .leading)
                                    .padding(.horizontal, 10).padding(.vertical, 6)
                                    .background(tab.id == selectedID ? Color.accentColor.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                            }.buttonStyle(.plain)
                                .id(tab.id)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("\(tab.title), Starting")
                                .accessibilityAddTraits(.isButton)
                                .accessibilityIdentifier("session.pending.\(tab.id.uuidString)")
                                .accessibilityAddTraits(tab.id == selectedID ? .isSelected : [])
                        }
                        if !finished.isEmpty {
                            Button { showFinished.toggle() } label: {
                                Label("Finished (\(finished.count))", systemImage: showFinished ? "chevron.down" : "chevron.right")
                            }.buttonStyle(.plain).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 8)
                                .accessibilityIdentifier("session.strip.finished")
                            if showFinished { ForEach(finished) { card($0).id($0.id).opacity(0.75) } }
                        }
                    }.padding(.horizontal, 10).padding(.vertical, 6)
                }.scrollIndicators(.hidden)
                    .onAppear { revealSelectedFinished(); if let selectedID { proxy.scrollTo(selectedID) } }
                    .onChange(of: selectedID) { _, _ in revealSelectedFinished(); if let selectedID { proxy.scrollTo(selectedID) } }
            }
            if !WorktreeSessions.finished(sessions).isEmpty {
                Button {
                    WorktreeSessions.finished(sessions).forEach(close)
                } label: {
                    Image(systemName: "rectangle.stack.badge.minus")
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.borderless)
                .help("Close all finished tabs")
                .accessibilityLabel("Close all finished tabs")
                .accessibilityIdentifier("session.strip.closeFinished")
                .padding(.horizontal, 8)
            }
        }.frame(height: 70).background(.bar)
    }
    private func cardHelp(_ session: Session) -> String {
        var lines = [session.title, session.launch.workingDirectory]
        if session.coordinationEnabled { lines.append("Chauffeur coordination on") }
        if let warning = session.conversationWarning { lines.append(warning) }
        if let warning = session.executableWarning { lines.append(warning) }
        return lines.joined(separator: "\n")
    }
    private func revealSelectedFinished() {
        if finished.contains(where: { $0.id == selectedID }) { showFinished = true }
    }
    private func card(_ session: Session) -> some View {
        let selected = session.id == selectedID
        let preset = session.launch.preset.kind.isAgent ? session.launch.preset.name : "Shell"
        let group = project.groups.first { $0.id == session.groupID }?.name ?? "Group unavailable"
        return Button { select(session) } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title).fontWeight(selected ? .semibold : .medium).lineLimit(1)
                HStack(spacing: 4) {
                    if session.coordinationEnabled {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .accessibilityLabel("Coordination on")
                            .accessibilityIdentifier("session.coordination.\(session.id.uuidString)")
                    }
                    if session.conversationWarning != nil || session.executableWarning != nil {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            .accessibilityLabel(session.executableWarning != nil ? "Agent was updated while running" : "Conversation also open in another session")
                    }
                    Text("\(preset) · \(group)").lineLimit(1)
                }.font(.caption).foregroundStyle(.secondary)
                if let status = session.visibleStatus {
                    Text(status).font(.caption).foregroundStyle(session.needsAttention ? .orange : .secondary).lineLimit(1)
                }
            }.frame(minWidth: 120, maxWidth: 220, alignment: .leading)
                .padding(.leading, 10).padding(.trailing, 30).padding(.vertical, 6)
                .background(selected ? Color.accentColor.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help(cardHelp(session))
            .accessibilityIdentifier("session.card.\(session.id.uuidString)")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .draggable("chauffeur-tab:\(project.id):\(session.id)")
            .overlay(alignment: .trailing) {
                Button { close(session) } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .background(hoveredCloseID == session.id ? Color.primary.opacity(0.14) : Color.clear, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain).padding(.trailing, 4)
                .onHover { hovering in
                    if hovering { hoveredCloseID = session.id }
                    else if hoveredCloseID == session.id { hoveredCloseID = nil }
                }
                .opacity(hoveredID == session.id ? 1 : 0)
                .allowsHitTesting(hoveredID == session.id)
                .accessibilityHidden(hoveredID != session.id)
                .accessibilityLabel("Close \(session.title)")
                .accessibilityIdentifier("session.close.\(session.id.uuidString)")
                .help("Close tab")
            }
            .onHover { hovering in
                if hovering { hoveredID = session.id }
                else if hoveredID == session.id { hoveredID = nil; hoveredCloseID = nil }
            }
            .dropDestination(for: String.self) { items, _ in
                guard let item = items.first,
                      item.hasPrefix("chauffeur-tab:\(project.id):"),
                      let source = UUID(uuidString: String(item.dropFirst("chauffeur-tab:\(project.id):".count))),
                      sessions.contains(where: { $0.id == source }), source != session.id else { return false }
                move(source, session.id)
                return true
            } isTargeted: { targeted in
                if targeted { dropTargetID = session.id }
                else if dropTargetID == session.id { dropTargetID = nil }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 6).stroke(dropTargetID == session.id ? Color.accentColor : Color.clear, lineWidth: 2)
                    .allowsHitTesting(false)
            }
            .contextMenu {
                Button("Session Details") { details(session) }
                Button("Rename…") { rename(session) }
                if session.canRestartConversation { Button("Restart Session…") { restart(session) } }
                if session.state.isLive { Button("Stop Session…") { details(session) } }
                else { Button("Delete Finished Session…", role: .destructive) { delete(session) } }
                Button("Reveal in Finder") { revealPath(session) }
            }
    }
}

struct WindowObserver: NSViewRepresentable {
    let projectID: UUID
    @ObservedObject var layout: ProjectLayout
    /// A translucent window shows the desktop wherever its content paints nothing.
    let translucent: Bool
    let handleKey: (NSEvent) -> Bool
    let didChangeFrame: () -> Void
    let didShow: () -> Void
    let didClose: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.parent = self
        guard !context.coordinator.closed else { return }
        DispatchQueue.main.async {
            guard !context.coordinator.closed, let window = view.window else { return }
            self.layout.window = window
            if context.coordinator.observedWindow !== window {
                window.identifier = NSUserInterfaceItemIdentifier("project-\(self.projectID.uuidString)")
                context.coordinator.observe(window)
            }
            context.coordinator.restoreFrame(window)
            if window.isOpaque == self.translucent {
                window.isOpaque = !self.translucent
                // Nearly clear rather than clear keeps the window's shadow and resize edges.
                window.backgroundColor = self.translucent ? NSColor.white.withAlphaComponent(0.001) : .windowBackgroundColor
            }
        }
    }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.stopMonitoringKeys()
    }
    @MainActor final class Coordinator {
        var parent: WindowObserver
        var keyMonitor: Any?
        func stopMonitoringKeys() {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }
        var observers: [AnyCancellable] = []
        var appliedFrame = false
        /// Set once the window closes; the coordinator then leaves it alone.
        var closed = false
        weak var observedWindow: NSWindow?
        init(parent: WindowObserver) { self.parent = parent }
        func observe(_ window: NSWindow) {
            observers.removeAll(); observedWindow = window; appliedFrame = false
            stopMonitoringKeys()
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
                guard let self, let window, window.isKeyWindow, event.window === window,
                      window.attachedSheet == nil else { return event }
                return self.parent.handleKey(event) ? nil : event
            }
            observers.append(NotificationCenter.default.publisher(for: NSWindow.didUpdateNotification, object: window).sink { [weak self, weak window] _ in
                guard let self, let window else { return }
                self.restoreFrame(window)
            })
            for event in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
                observers.append(NotificationCenter.default.publisher(for: event, object: window).throttle(for: .milliseconds(250), scheduler: DispatchQueue.main, latest: true).sink { [weak self, weak window] _ in
                    guard let self, let window else { return }
                    guard self.appliedFrame else { return }
                    let frame = NSStringFromRect(window.frame)
                    guard self.parent.layout.state.frame != frame else { return }
                    self.parent.layout.state.frame = frame
                    self.parent.layout.state.displayID = window.screen?.localizedName
                    self.parent.didChangeFrame()
                })
            }
            observers.append(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification, object: window).sink { [weak self] _ in
                guard let self else { return }
                // Each publisher holds its window strongly, and this coordinator lives
                // in that window's view hierarchy: cancel them, or the closed window
                // and its content stay alive and keep redrawing on every model change.
                // `closed` keeps later updates from observing the window again.
                self.closed = true
                self.parent.didClose()
                self.observers.removeAll(); self.stopMonitoringKeys()
            })
        }
        func restoreFrame(_ window: NSWindow) {
            // SwiftUI applies its default size before first showing the window.
            // Wait for both that step and the initial runtime layout snapshot.
            guard parent.layout.loaded, window.isVisible, !appliedFrame else { return }
            appliedFrame = true
            if let frame = parent.layout.state.frame {
                let saved = NSRectFromString(frame)
                if saved.width >= 880, saved.height >= 560, NSScreen.screens.contains(where: { $0.visibleFrame.intersects(saved) }) { window.setFrame(saved, display: true) }
            }
            parent.layout.state.frame = NSStringFromRect(window.frame)
            parent.layout.state.displayID = window.screen?.localizedName
            parent.didChangeFrame()
            parent.didShow()
        }
    }
}

private extension Session {
    var visibleStatus: String? {
        var parts: [String] = []
        if state == .turnFinished, let waiting { parts.append(waiting.label) }
        else if state != .activityUnknown { parts.append(statusLabel) }
        if pendingMessages > 0 { parts.append("\(pendingMessages) messages") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
