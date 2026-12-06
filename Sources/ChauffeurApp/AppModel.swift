import AppKit
import Combine
import Foundation
import ServiceManagement
import UniformTypeIdentifiers
import ChauffeurCore
import ChauffeurRemoteProtocol

struct AppSnapshot: Decodable, Sendable {
    var store = StoreSnapshot()
    var sessions: [Session] = []
    var messages: [Message] = []
    var delegations: [Delegation] = []
    var health: JSONValue = .null
    var settings = RetentionSettings()
    var snapshotStorage = SnapshotStorageStatus(budgetBytes: RetentionSettings().snapshotBudgetBytes)
    var errors: [ChauffeurError] = []
    var repositoryInventories: [RepositoryInventory]?
    var worktreeSetups: [WorktreeSetupRun]?
    var notifications: NotificationStatus?
    var remoteAccess: RemoteAccessStatus?
    var keepAwake: KeepAwakeStatus?
    var worktreeRemovalRequests: [WorktreeRemovalRequest]?
    init() {}
}

@MainActor final class AppModel: ObservableObject {
    @Published var appearance: AppAppearance {
        didSet {
            preferences.set(appearance.rawValue, forKey: AppAppearance.preferenceKey)
            applyAppearance()
        }
    }
    /// The default terminal font and colors; open terminals pick up changes immediately.
    @Published var terminalStyle: TerminalStyle {
        didSet { terminalStyle.save(to: preferences) }
    }
    private let preferences: UserDefaults
    @Published private var recentProjectIDs: [UUID]?
    private static let recentProjectsKey = "recentProjectIDs"
    var recentProjects: [Project] {
        let ids = recentProjectIDs ?? projects.map(\.id)
        return Array(ids.compactMap { project($0) }.prefix(10))
    }
    func recordRecentProject(_ id: UUID) {
        guard project(id) != nil else { return }
        let ids = [id] + recentProjects.map(\.id).filter { $0 != id }
        recentProjectIDs = Array(ids.prefix(10))
        preferences.set(recentProjectIDs?.map(\.uuidString), forKey: Self.recentProjectsKey)
    }
    func clearRecentProjects() {
        recentProjectIDs = []
        preferences.set([String](), forKey: Self.recentProjectsKey)
    }
    private func applyAppearance() { NSApplication.shared.appearance = appearance.nativeAppearance }
    /// `takeControl` is set only by Handoff: the window then takes the terminal from the phone.
    /// `unavailable` replaces the usual message when the session isn't on this Mac.
    struct Navigation: Equatable {
        var id = UUID(); let route: SessionRoute
        var takeControl = false
        var unavailable: String? = nil
    }
    struct ProjectNavigation: Equatable { var id = UUID(); let match: ProjectFolderMatch }
    struct FolderSelection: Identifiable { let id = UUID(); let path: String; let matches: [ProjectFolderMatch] }
    struct ProjectCreation: Identifiable { let id = UUID(); var folderPath: String? = nil; var teamID: UUID? = nil }
    @Published var projectCreation: ProjectCreation?
    @Published var pendingSessionRoute: Navigation? { didSet { refreshProjectModels() } }
    @Published var pendingProjectRoute: ProjectNavigation? { didSet { refreshProjectModels() } }
    @Published var folderSelection: FolderSelection?
    @Published private(set) var welcomePresentationID = UUID()
    private var pendingWelcomeRoute = false
    private var pendingFolderRoute: FolderRoute?
    private(set) var skipAutomaticWindowRestore = false
    var hasPendingNavigation: Bool { pendingWelcomeRoute || pendingSessionRoute != nil || pendingProjectRoute != nil || pendingFolderRoute != nil || folderSelection != nil || projectCreation != nil }
    var openProjectWindow: ((UUID) -> Void)?
    var openSetupWindow: ((UUID) -> Void)?
    /// Setup runs this app started; each opens its progress window when the runtime reports it.
    private var watchedSetupRuns = Set<UUID>()
    func watchSetupRun(_ id: UUID?) {
        guard let id else { return }
        watchedSetupRuns.insert(id); openWatchedSetupRuns()
    }
    private func openWatchedSetupRuns() {
        for run in snapshot.worktreeSetups ?? [] where watchedSetupRuns.remove(run.id) != nil { openSetupWindow?(run.id) }
    }
    var openWelcomeWindow: (() -> Void)?
    /// Opens a paired remote server's window, or the Remote Servers window for nil.
    var openRemoteHostWindow: ((UUID?) -> Void)?
    /// A remote server route from the menu bar, waiting for a window that can open it.
    private var pendingRemoteHostRoute: RemoteHostRoute?
    private var openedRouteID: UUID?
    func openSessionURL(_ url: URL) {
        historyDestination = nil
        if url == WelcomeRoute.url {
            skipAutomaticWindowRestore = true
            pendingSessionRoute = nil; pendingProjectRoute = nil; pendingFolderRoute = nil
            folderSelection = nil; projectCreation = nil
            pendingWelcomeRoute = true
            processPendingRoute()
            return
        }
        if let route = RemoteHostRoute(url: url) {
            // Remote windows don't need this Mac's projects; leave its windows as they are.
            skipAutomaticWindowRestore = true
            pendingRemoteHostRoute = route
            processPendingRoute()
            return
        }
        if let route = FolderRoute(url: url) {
            pendingWelcomeRoute = false
            skipAutomaticWindowRestore = true
            pendingSessionRoute = nil; pendingProjectRoute = nil; folderSelection = nil; projectCreation = nil
            pendingFolderRoute = route
            processPendingRoute()
            return
        }
        guard let route = SessionRoute(url: url) else { return }
        openSession(Navigation(route: route))
    }
    /// Opens the session an iPhone handed off and takes its terminal from the phone. The phone may
    /// be connected to another host, whose session this Mac can't open.
    func continueHandoff(_ handoff: SessionHandoff) {
        historyDestination = nil
        let route = SessionRoute(projectID: handoff.link.projectID, sessionID: handoff.link.sessionID)
        let name = handoff.title.isEmpty ? "The session" : "“\(handoff.title)”"
        let unavailable = handoff.hostName.map { "\(name) runs on \($0), not on this Mac." } ?? "\(name) isn’t on this Mac."
        openSession(Navigation(route: route, takeControl: true, unavailable: unavailable))
    }
    private func openSession(_ navigation: Navigation) {
        pendingWelcomeRoute = false
        skipAutomaticWindowRestore = true
        pendingFolderRoute = nil; pendingProjectRoute = nil; folderSelection = nil; projectCreation = nil
        pendingSessionRoute = navigation
        processPendingRoute()
    }
    func processPendingRoute() {
        if pendingWelcomeRoute, let openWelcomeWindow {
            pendingWelcomeRoute = false
            welcomePresentationID = UUID()
            openWelcomeWindow()
            NSApp.activate(ignoringOtherApps: true)
        }
        if let route = pendingRemoteHostRoute, let openRemoteHostWindow {
            pendingRemoteHostRoute = nil
            openRemoteHostWindow(route.hostID)
            NSApp.activate(ignoringOtherApps: true)
        }
        processFolderRoute()
        guard online, let navigation = pendingSessionRoute, let openProjectWindow else { return }
        guard project(navigation.route.projectID) != nil, session(navigation.route.sessionID)?.projectID == navigation.route.projectID else {
            error = navigation.unavailable ?? "The notification's project or session is no longer available."
            pendingSessionRoute = nil; openWelcomeWindow?(); return
        }
        guard openedRouteID != navigation.id else { return }
        openedRouteID = navigation.id
        openProjectWindow(navigation.route.projectID)
        NSApp.activate(ignoringOtherApps: true)
    }
    private func processFolderRoute() {
        guard online, let route = pendingFolderRoute, openProjectWindow != nil, openWelcomeWindow != nil else { return }
        pendingFolderRoute = nil
        do {
            let path = try Paths.directory(route.path)
            let matches = ProjectFolderResolver.matches(path: path, projects: projects, worktrees: snapshot.store.worktrees.map(\.value), inventories: snapshot.repositoryInventories ?? [])
            if matches.count == 1 { chooseProjectForFolder(matches[0]) }
            else if matches.isEmpty {
                projectCreation = ProjectCreation(folderPath: path)
                openWelcomeWindow?()
            } else {
                folderSelection = FolderSelection(path: path, matches: matches)
                openWelcomeWindow?()
            }
            NSApp.activate(ignoringOtherApps: true)
        } catch {
            self.error = error.localizedDescription; openWelcomeWindow?()
        }
    }
    func chooseProjectForFolder(_ match: ProjectFolderMatch) {
        guard project(match.projectID) != nil else { folderSelection = nil; return }
        folderSelection = nil
        pendingProjectRoute = ProjectNavigation(match: match)
        openProjectWindow?(match.projectID)
        NSApp.activate(ignoringOtherApps: true)
    }
    private var selectionHistory = SessionSelectionHistory()
    private var historyDestination: UUID?
    func recordSessionSelection(_ id: UUID?) {
        if let destination = historyDestination, session(destination) == nil { historyDestination = nil }
        guard let id, session(id) != nil else { return }
        if let destination = historyDestination {
            guard id == destination else { return }
            historyDestination = nil
        }
        selectionHistory.record(id)
    }
    func forgetSessionSelection(_ id: UUID) {
        selectionHistory.remove(id)
        if historyDestination == id { historyDestination = nil }
    }
    func navigateSessionHistory(_ direction: Int) {
        let available = Set(snapshot.sessions.filter { project($0.projectID)?.archived == false }.map(\.id))
        guard let id = selectionHistory.move(direction, available: available), let target = session(id) else { return }
        historyDestination = id
        pendingSessionRoute = Navigation(route: SessionRoute(projectID: target.projectID, sessionID: id))
        processPendingRoute()
    }
    var didRestoreWorkspace = false
    @Published var snapshot = AppSnapshot() { didSet { refreshProjectModels() } }
    @Published var online = false { didSet { refreshProjectModels() } }
    /// Models of open project windows; each publishes only its own project's changes.
    /// Held weakly: a closed window's view releases its model.
    private var projectModels: [UUID: WeakProjectModel] = [:]
    private struct WeakProjectModel { weak var value: ProjectModel? }
    func projectModel(_ id: UUID) -> ProjectModel {
        if let known = projectModels[id]?.value { return known }
        let created = ProjectModel(id: id, slice: projectSlice(id)); projectModels[id] = WeakProjectModel(value: created); return created
    }
    private func refreshProjectModels() {
        projectModels = projectModels.filter { $0.value.value != nil }
        for (id, reference) in projectModels { reference.value?.update(projectSlice(id)) }
    }
    private func projectSlice(_ id: UUID) -> ProjectModel.Slice {
        let project = snapshot.store.projects.first { $0.value.id == id }?.value
        let inventories = snapshot.repositoryInventories.map { all in
            (project?.folders ?? []).compactMap { all.observation(for: $0.canonicalPath) }.map { observation in
                var observation = observation; observation.observedAt = .distantPast; return observation
            }
        }
        return ProjectModel.Slice(project: project, sessions: sessions(in: id), worktrees: snapshot.store.worktrees.map(\.value).filter { $0.projectID == id },
            checkoutNotes: snapshot.store.checkoutNotes.map(\.value).filter { $0.projectID == id },
            inventories: inventories, online: online, keepFinishedSessions: snapshot.settings.keepFinishedSessions,
            pendingSessionRoute: pendingSessionRoute.flatMap { $0.route.projectID == id ? $0 : nil },
            pendingProjectRoute: pendingProjectRoute.flatMap { $0.match.projectID == id ? $0 : nil })
    }
    @Published private(set) var isConnecting = true
    private var connectionTimeout: Task<Void, Never>?

    private func beginConnecting() {
        connectionTimeout?.cancel()
        isConnecting = true
        serviceMessage = "Connecting to background service…"
        connectionTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self, !online else { return }
            isConnecting = false
            serviceMessage = "The background service is taking longer than expected. Try starting it again."
        }
    }
    private func finishConnecting() {
        connectionTimeout?.cancel(); connectionTimeout = nil
        if isConnecting { isConnecting = false }
    }
    @Published var serviceMessage = "Connecting to background service…"
    @Published private(set) var serviceRegistrationError: String?
    @Published private(set) var isRestartingService = false
    @Published private(set) var isStoppingService = false
    @Published private(set) var isServiceStopped = false
    var canStopService: Bool { !usesCustomSocket && !isRestartingService && !isStoppingService && !isServiceStopped && (online || service.status == .enabled || service.status == .requiresApproval) }
    @Published private(set) var isExportingDiagnostics = false
    private(set) var snapshotReceivedAt: Date?
    /// Identifies the applied snapshot by its significant content. Cleared on
    /// reconnect and after local edits to `snapshot`, so the next push applies.
    private var snapshotKey: String?
    private struct SnapshotUpdate: Sendable {
        let key: String
        /// `nil` when the content matches the applied snapshot.
        let snapshot: AppSnapshot?
    }
    /// Runs off the main actor; a snapshot identical to the applied one is not decoded.
    private nonisolated static func decode(_ result: JSONValue, unlessKey current: String?) async throws -> SnapshotUpdate {
        try await Task.detached {
            let key = try SnapshotChange.key(result)
            return SnapshotUpdate(key: key, snapshot: key == current ? nil : try result.decode(AppSnapshot.self))
        }.value
    }
    /// Publishes only a changed snapshot: every window observing the model redraws on each assignment.
    private func apply(_ update: SnapshotUpdate) {
        if let received = update.snapshot { snapshot = received; snapshotKey = update.key; openWatchedSetupRuns() }
        snapshotReceivedAt = Date()
    }
    private var serviceDiagnosticError: NSError?
    private(set) var initialServiceStatus: Int?
    @Published var error: String?
    @Published private(set) var keepAwakeMutationPending = false
    @Published private(set) var keepAwakeMutationError: String?
    @Published private(set) var stopAllPresented = false
    @Published private(set) var isStoppingAll = false
    @Published var openProjects = Set<UUID>()
    var isTerminating = false
    let socketPath: String
    private var observation: Task<Void, Never>?
    private var connection: SocketConnection?
    private var connectionGeneration = 0
    private var pendingWindows: [UUID: WindowState] = [:]
    private var windowVersions: [UUID: String] = [:]
    private var windowConflicts = Set<UUID>()
    private var windowWriter: Task<Void, Never>?
    private var wakeObserver: AnyCancellable?
    private let service = SMAppService.agent(plistName: "dev.chauffeur.runtime.plist")
    private var attemptedIdentityRepair = false
    private var usesCustomSocket: Bool {
        RuntimeConnectionPolicy.usesCustomSocket(
            ProcessInfo.processInfo.environment["CHAUFFEUR_SOCKET"],
            defaultSocket: Paths.applicationSupport.appendingPathComponent("runtime/runtime.sock").path)
    }
    private lazy var expectedRuntimeIdentity: RuntimeIdentity? = {
        let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/ChauffeurRuntime")
        let root = URL(fileURLWithPath: socketPath).deletingLastPathComponent().deletingLastPathComponent()
        return try? RuntimeIdentity(executable: executable, dataRoot: root)
    }()
    var runtimeIdentity: RuntimeIdentity? { try? snapshot.health["identity"].decode(RuntimeIdentity.self) }
    var runtimeConnectionVerified: Bool { online && !usesCustomSocket }

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        recentProjectIDs = preferences.stringArray(forKey: Self.recentProjectsKey)?.compactMap(UUID.init(uuidString:))
        appearance = AppAppearance(rawValue: preferences.string(forKey: AppAppearance.preferenceKey) ?? "") ?? .system
        terminalStyle = TerminalStyle(preferences: preferences)
        var configuredSocket = ProcessInfo.processInfo.environment["CHAUFFEUR_SOCKET"]
        #if DEBUG
        // Exercise the real bundled SMAppService registration with a private
        // test job/store. CHAUFFEUR_SOCKET intentionally bypasses registration.
        configuredSocket = configuredSocket ?? ProcessInfo.processInfo.environment["CHAUFFEUR_SERVICE_PROBE_SOCKET"]
        #endif
        socketPath = configuredSocket ?? Paths.applicationSupport.appendingPathComponent("runtime/runtime.sock").path
        wakeObserver = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification).sink { [weak self] _ in
            Task { @MainActor in self?.reconnect() }
        }
        applyAppearance()
    }
    var projects: [Project] { snapshot.store.projects.map(\.value).sorted { $0.lastOpenedAt > $1.lastOpenedAt } }
    var presetSets: [PresetSet] { snapshot.store.presetSets.map(\.value) }
    var presets: [AgentPreset] { snapshot.store.presets.map(\.value) }
    func project(_ id: UUID) -> Project? { projects.first { $0.id == id } }
    func sessions(in projectID: UUID) -> [Session] { snapshot.sessions.filter { $0.projectID == projectID } }
    func setName(_ id: UUID) -> String { presetSets.first { $0.id == id }?.name ?? "Unresolved team" }
    func session(_ id: UUID?) -> Session? { snapshot.sessions.first { $0.id == id } }
    /// Where a session's links open: its team's browser, by the team it launched with, else its project's.
    func linkBrowser(forSession id: UUID) -> LinkBrowser? {
        guard let session = session(id) else { return nil }
        let teamID = session.launch.teamID ?? project(session.projectID)?.presetSetID
        return presetSets.first { $0.id == teamID }?.linkBrowser
    }

    func start() {
        guard observation == nil else { return }
        beginConnecting()
        #if DEBUG
        NativeProbe.start(model: self)
        LauncherProbe.start(model: self)
        QuickSessionProbe.start(model: self)
        #endif
        if !usesCustomSocket { registerService() }
        #if DEBUG
        ServiceProbe.start(model: self)
        #endif
        observation = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if isRestartingService || isStoppingService || isServiceStopped { try? await Task.sleep(for: .milliseconds(100)); continue }
                let generation = connectionGeneration
                do {
                    let socket = try SocketConnection(path: socketPath)
                    connection = socket
                    snapshotKey = nil
                    defer { socket.close() }
                    try await socket.sendAsync(IPCRequest("subscribe"))
                    while !Task.isCancelled {
                        let response = try await socket.receiveAsync(IPCResponse.self)
                        guard response.version == WireProtocol.major else { throw ChauffeurError("protocol_mismatch", "App and service versions differ. Restart the background service") }
                        if let failure = response.error { throw failure }
                        guard let result = response.result else { continue }
                        let update = try await Self.decode(result, unlessKey: snapshotKey)
                        guard generation == connectionGeneration, !isRestartingService, !isStoppingService, !isServiceStopped else { break }
                        if let received = update.snapshot, !usesCustomSocket {
                            guard let expected = expectedRuntimeIdentity else {
                                throw ChauffeurError("runtime_identity_unavailable", "Cannot verify the bundled runtime. Rebuild or reinstall Chauffeur")
                            }
                            guard (try? received.health["identity"].decode(RuntimeIdentity.self)) == expected else {
                                // Repair once per app launch. Never accept a snapshot from
                                // another installation, or repeatedly restart competing apps.
                                if !attemptedIdentityRepair {
                                    attemptedIdentityRepair = true
                                    restartService()
                                    break
                                }
                                throw ChauffeurError("runtime_mismatch", "The background service belongs to a different app build or location. Restart Service from Runtime settings")
                            }
                            if let fingerprint = runtimeBuildFingerprint { preferences.set(fingerprint, forKey: "registeredRuntimeBuild") }
                        }
                        apply(update)
                        finishConnecting()
                        let message = "\(usesCustomSocket ? "Custom" : AppBuild.current.rawValue) service running\(usesCustomSocket ? "" : " · verified") · \(snapshot.sessions.filter { $0.state.isLive }.count) live sessions"
                        if !online { online = true }
                        if serviceMessage != message { serviceMessage = message }
                        processPendingRoute()
                    }
                } catch {
                    guard generation == connectionGeneration else { continue }
                    snapshotKey = nil
                    if online { online = false }
                    if !usesCustomSocket && service.status == .requiresApproval {
                        finishConnecting()
                        serviceMessage = "Allow Chauffeur in System Settings → Login Items & Extensions"
                    } else if let serviceRegistrationError {
                        finishConnecting(); serviceMessage = serviceRegistrationError
                    } else if !isConnecting || !["service_unavailable", "connection_closed"].contains((error as? ChauffeurError)?.code ?? "") {
                        finishConnecting()
                        serviceMessage = (error as? ChauffeurError)?.message ?? "Background service disconnected"
                    }
                }
                try? await Task.sleep(for: .milliseconds(isConnecting ? 200 : 1000))
            }
        }
    }
    func reconnect() {
        connection?.close()
    }
    func registerService(forceRestart: Bool = false) {
        guard !isRestartingService, !isStoppingService else { return }
        if !online { beginConnecting() }
        guard !usesCustomSocket else { reconnect(); return }
        isServiceStopped = false
        if initialServiceStatus == nil { initialServiceStatus = service.status.rawValue }
        do {
            // An embedded agent without a background-task record may report
            // notFound before its first registration. Let register validate it.
            let needsRegistration = service.status == .notRegistered || service.status == .notFound
            #if DEBUG
            // Record this boot before launchd can start the runtime (see DebugServiceBoot).
            try? DebugServiceBoot.record(dataRoot: serviceDataRoot)
            #endif
            if needsRegistration { try service.register() }
            serviceRegistrationError = nil; serviceDiagnosticError = nil
            #if DEBUG
            // A Debug runtime that launchd started at login has exited. Start it
            // again; launchctl leaves a running job alone.
            if service.status == .enabled && !needsRegistration && !forceRestart && preferences.string(forKey: "registeredRuntimeBuild") == runtimeBuildFingerprint {
                Task { try? await self.kickstartRuntimeProcess(restart: false) }
            }
            #endif
            if service.status == .requiresApproval { finishConnecting(); serviceMessage = "Allow Chauffeur in System Settings → Login Items & Extensions" }
            else if service.status == .enabled && !needsRegistration && (forceRestart || preferences.string(forKey: "registeredRuntimeBuild") != runtimeBuildFingerprint) {
                // SMAppService can retain a previous helper's launch constraint,
                // even after unregistering it. Refresh registration for new code.
                restartService()
            }
        } catch {
            finishConnecting()
            serviceRegistrationError = "Background service could not register: \(error.localizedDescription)"
            serviceDiagnosticError = error as NSError
            serviceMessage = serviceRegistrationError!
        }
    }
    var serviceStatus: String {
        if usesCustomSocket { return "customConnection" }
        switch service.status {
        case .notRegistered: return "notRegistered"
        case .enabled: return "enabled"
        case .requiresApproval: return "requiresApproval"
        case .notFound: return "notFound"
        @unknown default: return "unknown"
        }
    }
    func stopService() {
        guard canStopService else { return }
        isStoppingService = true
        Task {
            do { try await finishStoppingService() }
            catch { self.error = error.localizedDescription }
        }
    }
    func stopBackgroundService() async throws {
        guard !usesCustomSocket, !isRestartingService, !isStoppingService else {
            throw ChauffeurError("service_unavailable", "The background service cannot be stopped while it is changing or using a custom connection.")
        }
        isStoppingService = true
        try await finishStoppingService()
    }
    private func finishStoppingService() async throws {
        finishConnecting()
        defer { isStoppingService = false }
        await finishPendingWindowWrites()
        connectionGeneration += 1
        connection?.close()
        online = false
        serviceMessage = "Stopping background service…"
        do {
            // Unregister instead of killing the process: launchd must not
            // immediately relaunch the service's KeepAlive job.
            if service.status != .notRegistered { try await service.unregister() }
            isServiceStopped = true
            serviceRegistrationError = nil; serviceDiagnosticError = nil
            serviceMessage = "Background service stopped"
        } catch {
            serviceRegistrationError = "Background service could not stop: \(error.localizedDescription)"
            serviceDiagnosticError = error as NSError
            serviceMessage = serviceRegistrationError!
            throw error
        }
    }
    func restartService() {
        guard beginServiceRestart() else { return }
        Task {
            do { try await completeServiceRestart() }
            catch { self.error = error.localizedDescription }
        }
    }
    private lazy var runtimeBuildFingerprint: String? = {
        let plist = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchAgents/dev.chauffeur.runtime.plist")
        guard let configuration = try? Data(contentsOf: plist) else { return nil }
        return expectedRuntimeIdentity?.registrationFingerprint(plist: configuration)
    }()
    func restartRegisteredService() async throws {
        guard beginServiceRestart() else { return }
        try await completeServiceRestart()
    }
    private func beginServiceRestart() -> Bool {
        guard !usesCustomSocket else { reconnect(); return false }
        guard !isRestartingService, !isStoppingService else { return false }
        isServiceStopped = false
        // Set this synchronously, before startup can subscribe to the old helper.
        isRestartingService = true
        beginConnecting()
        connectionGeneration += 1
        connection?.close(); online = false
        return true
    }
    private func completeServiceRestart() async throws {
        defer { isRestartingService = false }
        do {
            serviceMessage = "Restarting background service…"
            if service.status == .enabled { try await service.unregister() }
            try service.register()
            if service.status == .enabled {
                // Refreshing SMAppService registration can leave the previous
                // process alive. Explicitly replace the registered launchd job's
                // process, using the bundled label (including private test jobs).
                try await kickstartRuntimeProcess(restart: true)
            }
            serviceRegistrationError = nil; serviceDiagnosticError = nil; reconnect()
            if service.status == .requiresApproval {
                finishConnecting()
                serviceMessage = "Allow Chauffeur in System Settings → Login Items & Extensions"
            }
            // Record this registration only after a matching runtime connects.
            // The subscription reconnects when startup finishes. An immediate
            // snapshot request would report a spurious error during shell setup.
        } catch {
            finishConnecting()
            serviceRegistrationError = "Background service could not restart: \(error.localizedDescription)"
            serviceDiagnosticError = error as NSError
            serviceMessage = serviceRegistrationError!
            throw error
        }
    }
    private var serviceDataRoot: URL { URL(fileURLWithPath: socketPath).deletingLastPathComponent().deletingLastPathComponent() }
    #if DEBUG
    /// Debug builds keep the background service only while the app runs, so it
    /// is not registered at the next login. Probes keep it to test the release
    /// lifetime, as does a quit that leaves sessions running.
    /// Returns whether it unregistered the service.
    func unregisterDebugServiceForQuit() async -> Bool {
        let environment = ProcessInfo.processInfo.environment
        guard !usesCustomSocket, !isServiceStopped,
              environment["CHAUFFEUR_SERVICE_PROBE_DIR"] == nil, environment["CHAUFFEUR_SERVICE_PROBE_SOCKET"] == nil,
              !snapshot.sessions.contains(where: { $0.state.isLive }),
              service.status != .notRegistered else { return false }
        connectionGeneration += 1
        connection?.close()
        return (try? await service.unregister()) != nil
    }
    #endif
    /// Starts the registered launchd job's process; with `restart`, replaces it.
    private func kickstartRuntimeProcess(restart: Bool) async throws {
        let plist = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchAgents/dev.chauffeur.runtime.plist")
        let configuration = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil)
        guard let label = (configuration as? [String: Any])?["Label"] as? String, !label.isEmpty else {
            throw ChauffeurError("service_restart_failed", "The bundled background service has no launchd label")
        }
        let job = "gui/\(getuid())/\(label)"
        try await Task.detached {
            let process = Process()
            let errors = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = restart ? ["kickstart", "-k", job] : ["kickstart", job]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = errors
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let detail = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                throw ChauffeurError("service_restart_failed", "launchd could not restart the background service (\(process.terminationStatus)): \(detail)")
            }
        }.value
    }
    func openServiceSettings() { SMAppService.openSystemSettingsLoginItems() }
    func call(_ method: String, _ params: JSONValue = .object([:]), responseTimeout: Int = 30) async throws -> JSONValue {
        try await RuntimeClient.call(IPCRequest(method, params: params), socketPath: socketPath, responseTimeout: responseTimeout)
    }
    /// Creating a worktree waits for Git's checkout and the folder's setup script.
    static let worktreeSetupResponseTimeout = 1_260
    /// The ticket that pasted launch-form text names, with the folder's branch template applied.
    func resolveTicket(projectID: UUID, folderID: UUID, text: String) async throws -> TicketResolution? {
        let result = try await call("resolveTicket", .object(["projectID": .string(projectID.uuidString), "folderID": .string(folderID.uuidString), "text": .string(text)]))
        return result["ticket"] == .null ? nil : try result["ticket"].decode(TicketResolution.self)
    }
    /// Whether a session's terminal is waiting at its own prompt. An
    /// unreachable service counts as active so closing still asks first.
    func terminalActivity(_ sessionID: UUID) async -> TerminalActivity {
        guard online, let result = try? await call("sessionActivity", .object(["sessionID": .string(sessionID.uuidString)])),
              let activity = try? result.decode(TerminalActivity.self) else { return TerminalActivity(idle: false, command: nil) }
        return activity
    }
    func refresh() async throws {
        let generation = connectionGeneration
        let result = try await call("snapshot")
        let update = try await Self.decode(result, unlessKey: snapshotKey)
        guard generation == connectionGeneration, !isRestartingService, !isStoppingService, !isServiceStopped else { return }
        apply(update)
        if !online { online = true }
        processPendingRoute()
    }
    @discardableResult
    func setKeepAwakeSettings(_ settings: KeepAwakeSettings) async -> Bool {
        await mutateKeepAwake("setKeepAwakeSettings", params: (try? .from(settings)) ?? .object([:]))
    }
    @discardableResult
    func setKeepAwakeTimer(until: Date?) async -> Bool {
        let request = KeepAwakeTimerRequest(until: until)
        return await mutateKeepAwake("setKeepAwakeTimer", params: (try? .from(request)) ?? .object([:]))
    }
    private func mutateKeepAwake(_ method: String, params: JSONValue) async -> Bool {
        guard !keepAwakeMutationPending else { return false }
        keepAwakeMutationPending = true
        keepAwakeMutationError = nil
        defer { keepAwakeMutationPending = false }
        do {
            snapshot.keepAwake = try await call(method, params).decode(KeepAwakeStatus.self); snapshotKey = nil
            try? await refresh()
            return true
        } catch {
            keepAwakeMutationError = error.localizedDescription
            try? await refresh()
            return false
        }
    }
    private var diagnosticApp: DiagnosticApp {
        DiagnosticApp(version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, service: serviceStatus, error: serviceDiagnosticError)
    }
    func cachedDiagnostics() -> DiagnosticsReport {
        var report = DiagnosticsReport(sessions: snapshot.sessions, health: snapshot.health, errors: snapshot.store.errors + (snapshot.repositoryInventories ?? []).compactMap(\.error) + snapshot.errors,
            observation: snapshotReceivedAt == nil ? .unavailable : .cached, observedAt: snapshotReceivedAt)
        report.app = diagnosticApp
        return report
    }
    func makeDiagnostics() async -> DiagnosticsReport {
        do {
            var report = try await call("diagnostics").decode(DiagnosticsReport.self)
            guard report.schemaVersion == 1 else { return cachedDiagnostics() }
            report.app = diagnosticApp
            return report
        } catch { return cachedDiagnostics() }
    }
    func exportDiagnostics() {
        guard !isExportingDiagnostics else { return }
        let panel = NSSavePanel()
        panel.title = "Export Diagnostics"; panel.nameFieldStringValue = "Chauffeur-diagnostics.json"
        panel.allowedContentTypes = [.json]
        panel.message = "Includes session paths, versions, state, and error codes. Paths can identify your user account and projects."
        isExportingDiagnostics = true
        panel.begin { [weak self] response in
            guard let self else { return }
            guard response == .OK, let destination = panel.url else { self.isExportingDiagnostics = false; return }
            Task {
                defer { self.isExportingDiagnostics = false }
                let report = await self.makeDiagnostics()
                do { try await Task.detached { try report.write(to: destination) }.value }
                catch { self.error = error.localizedDescription }
            }
        }
    }
    func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await operation(); try await refresh() }
            catch { self.error = error.localizedDescription; try? await refresh() }
        }
    }
    /// Deletes worktrees whose checkout is already gone, one at a time so the
    /// service never removes two from one repository at once, keeping their
    /// branches as the single-worktree sheet does. A worktree the service refuses
    /// does not stop the rest; the refusals are thrown together at the end.
    func deleteFinishedWorktrees(_ rows: [CheckoutRow], projectID: UUID, deleted: (CheckoutRow) -> Void = { _ in }) async throws {
        var failures: [String] = []
        for row in rows {
            do {
                _ = try await call("deleteWorktree", .object(["projectID": .string(projectID.uuidString), "folderID": .string(row.folderID.uuidString), "path": .string(row.path),
                                                             "discardChanges": .bool(false), "keepBranch": .bool(true), "forceDeleteBranch": .bool(false)]), responseTimeout: 300)
                deleted(row)
            } catch {
                failures.append("\(row.title): \(error.localizedDescription)")
            }
        }
        guard failures.isEmpty else {
            throw ChauffeurError("worktree_cleanup_failed", "Could not delete \(failures.count) of \(rows.count) worktrees. " + failures.joined(separator: "; "))
        }
    }
    /// Returns the worktree record ID for a checkout, registering the Git
    /// worktree first when Chauffeur has no record yet. The main checkout has none.
    func worktreeID(for row: CheckoutRow, project: Project) async throws -> UUID? {
        if row.isMain { return nil }
        if let id = row.worktreeID { return id }
        let stored = try await call("registerWorktree", .object(["projectID": .string(project.id.uuidString), "folderID": .string(row.folderID.uuidString), "path": .string(row.path)])).decode(Stored<Worktree>.self)
        try await refresh()
        return stored.value.id
    }
    /// Starts a login shell in a checkout as a service-backed session.
    func launchShell(project: Project, folder: ProjectFolder, worktreeID: UUID?, branch: String, sessionID: UUID = UUID()) async throws -> Session {
        guard let group = project.groups.first(where: { $0.isDefault && !$0.archived }) ?? project.groups.first(where: { !$0.archived }) else {
            throw ChauffeurError("missing_group", "Add an active group to this project before opening a shell")
        }
        let title = "Shell · \(branch.isEmpty ? folder.name : branch)"
        let request = LaunchRequest.shell(projectID: project.id, groupID: group.id, folderID: folder.id, title: title, worktreeID: worktreeID, retryKey: sessionID)
        let session = try await call("launch", .from(request)).decode(Session.self)
        try await refresh()
        return session
    }
    func save<T: ChauffeurCore.Record>(_ method: String, _ value: T, version: String?) async throws {
        _ = try await call(method, .object(["record": try .from(value), "version": version.map(JSONValue.string) ?? .null]))
        try await refresh()
    }
    func checkoutNoteVersion(_ id: UUID?) -> String? { snapshot.store.checkoutNotes.first { $0.value.id == id }?.version }
    /// Replaces a checkout's note; empty text removes it. `version` is the note the edit began from, `nil` for a new one.
    func saveCheckoutNote(projectID: UUID, folderID: UUID, path: String, text: String, version: String?) async throws {
        _ = try await call("saveCheckoutNote", .object(["projectID": .string(projectID.uuidString), "folderID": .string(folderID.uuidString), "path": .string(path),
                                                        "text": .string(text), "version": version.map(JSONValue.string) ?? .null]))
        try await refresh()
    }
    func projectVersion(_ id: UUID) -> String? { snapshot.store.projects.first { $0.value.id == id }?.version }
    func saveProject(_ value: Project, version: String?) async throws {
        try await save("saveProject", value, version: version)
    }
    func projectOpened(_ id: UUID) {
        recordRecentProject(id)
        openProjects.insert(id)
        guard var project = project(id) else { return }
        let version = projectVersion(id)
        project.lastOpenedAt = Date(); perform { try await self.saveProject(project, version: version) }
    }
    func saveWindow(_ state: WindowState) {
        guard !windowConflicts.contains(state.id) else { return }
        pendingWindows[state.id] = state
        guard windowWriter == nil else { return }
        windowWriter = Task {
            defer { windowWriter = nil }
            while let id = pendingWindows.keys.first {
                if !online || isRestartingService { try? await Task.sleep(for: .milliseconds(100)); continue }
                guard let value = pendingWindows.removeValue(forKey: id) else { continue }
                do {
                    let response = try await call("saveWindow", .object(["record": try .from(value), "version": windowVersions[id].map(JSONValue.string) ?? .null]))
                    let stored = try response.decode(Stored<WindowState>.self)
                    windowVersions[id] = stored.version
                    snapshot.store.windows.removeAll { $0.value.id == id }; snapshot.store.windows.append(stored); snapshotKey = nil
                } catch {
                    if (error as? ChauffeurError)?.code == "service_unavailable" {
                        // No connection was opened, so the write was never sent.
                        // Keep the newest queued layout and retry after reconnect.
                        if pendingWindows[id] == nil { pendingWindows[id] = value }
                        online = false; connection?.close()
                        continue
                    }
                    pendingWindows.removeValue(forKey: id); windowConflicts.insert(id)
                    self.error = "\(error.localizedDescription)\nClose and reopen this project window to reload its saved layout."
                    try? await refresh()
                }
            }
        }
    }
    func beginWindowEditing(_ id: UUID) {
        windowVersions[id] = snapshot.store.windows.first { $0.value.id == id }?.version
        windowConflicts.remove(id)
    }
    func confirmStopAllAndQuit() {
        guard !stopAllPresented, !isStoppingAll else { return }
        let targets = snapshot.sessions.filter { $0.state.isLive }.map {
            StopAllConfirmation.Target(id: $0.id, label: "\(project($0.projectID)?.name ?? "Project unavailable") · \($0.title)")
        }
        stopAllPresented = true
        StopAllConfirmation.show(targets: targets) { [weak self] confirmed in
            guard let self else { return }
            self.stopAllPresented = false
            if confirmed { self.stopAllAndQuit(targets: targets.map(\.id)) }
        }
    }
    private func stopAllAndQuit(targets: [UUID]) {
        guard !isStoppingAll else { return }
        isStoppingAll = true
        Task {
            defer { isStoppingAll = false }
            do {
                for id in targets { _ = try await call("stop", .object(["sessionID": .string(id.uuidString), "force": .bool(false)])) }
                try await Task.sleep(for: .seconds(1)); try await refresh()
                let remaining = snapshot.sessions.filter { targets.contains($0.id) && $0.state.isLive }
                guard remaining.isEmpty else { throw ChauffeurError("sessions_still_running", "Some sessions are still stopping. Use Force Stop in their details, then quit") }
                quit()
            } catch { StopAllConfirmation.failure(error.localizedDescription) }
        }
    }
    func finishPendingWindowWrites() async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while windowWriter != nil && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }
    func quit() {
        Task {
            await finishPendingWindowWrites()
            NSApplication.shared.terminate(nil)
        }
    }
}

@MainActor enum FilePanels {
    static func directory(title: String = "Choose an existing folder", startingAt directory: URL? = nil, showsHiddenFiles: Bool = false) -> String? {
        let panel = NSOpenPanel(); panel.title = title; panel.canChooseFiles = false; panel.canChooseDirectories = true
        if let directory { panel.directoryURL = directory }
        panel.showsHiddenFiles = showsHiddenFiles
        panel.canCreateDirectories = false; panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
    static func executable() -> String? {
        let panel = NSOpenPanel(); panel.title = "Choose CLI executable"; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
    static func reveal(_ path: String) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
}
