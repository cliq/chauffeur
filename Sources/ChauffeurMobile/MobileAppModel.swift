import Foundation
import Observation
import SwiftUI
import UIKit
import ChauffeurRemoteProtocol
import ChauffeurRemoteClient
import ChauffeurTerminalInterface
import ChauffeurTerminalTesting
import ChauffeurTerminalSwiftTerm

/// Where a launch will run: an existing checkout, or a worktree the Mac creates first.
struct LaunchLocation: Hashable {
    enum Checkout: Hashable {
        /// An existing checkout, identified by its path (`CheckoutSummary.id`).
        case existing(path: String)
        case newWorktree(NewWorktreeDraft)
    }

    var projectID: UUID
    var folderID: UUID
    var checkout: Checkout
}

/// The worktree chosen on the new-worktree step, created by the Mac when the session launches.
struct NewWorktreeDraft: Hashable {
    var branch: String
    var baseRef: String
    var reuseExistingBranch: Bool
    /// The Mac's preview of where the worktree goes, shown on the Launch screen.
    var destination: String?

    var spec: WorktreeCreationSpec {
        WorktreeCreationSpec(branch: branch, baseRef: reuseExistingBranch ? "HEAD" : baseRef, reuseExistingBranch: reuseExistingBranch)
    }
}

/// What an earlier step fills in on the Launch screen, such as a ticket's title and task.
struct LaunchPrefill: Hashable {
    var title: String?
    var task: String?
}

enum MobileRoute: Hashable {
    case sessions
    case terminal
    case progress(sessionID: UUID)
    case documents(sessionID: UUID)
    case document(sessionID: UUID, path: String)
    /// A checkout's commits, one of its changesets, and one file's diff.
    case changes(WorktreeReview)
    case changeset(WorktreeReview, WorktreeReview.Target)
    case fileDiff(WorktreeReview, WorktreeReview.Target, fileID: String)
    /// A view a plugin file on the Mac offers for the session, such as a device's screen.
    case pluginView(sessionID: UUID, view: PluginViewSummary)
    /// Agent requests this phone made on its network.
    case networkLog
    /// The new-session steps: project, repository, checkout, an optional new worktree, then Launch.
    /// `MobileAppModel.newSessionRoute` skips a step that has only one choice.
    case newSession
    case repository(projectID: UUID)
    case checkout(projectID: UUID, folderID: UUID)
    /// `baseRef` optionally preselects the new branch's starting point.
    case newWorktree(projectID: UUID, folderID: UUID, baseRef: String? = nil)
    case launch(LaunchLocation, prefill: LaunchPrefill = LaunchPrefill())
    /// A suspended project's sessions, to restore.
    case restoreProject(projectID: UUID)
}

/// A checkout this phone launched in, remembered so the new-session flow can offer it again.
struct RecentLaunch: Codable, Hashable {
    var projectID: UUID
    var folderID: UUID
    var checkoutPath: String
    var date: Date
}

/// What the Launch screen shows after `MobileAppModel.launch` returns.
enum LaunchOutcome {
    case launched(sessionID: UUID)
    /// `worktreeCreated` means the Mac kept a worktree for this operation key; a retry launches in it.
    case failed(message: String, worktreeCreated: Bool)
}

/// The app coordinator: the paired Macs, the `RemoteHostSession` for the selected one, the
/// navigation path, and the terminal tabs open on this phone. Views read connection state and
/// inventory through here.
@MainActor
@Observable
final class MobileAppModel {
    /// The Mac runtime's main port for this build; pairing listens on the next port.
    static let defaultPort: Int = {
        #if DEBUG
        RemoteProtocol.debugPort
        #else
        RemoteProtocol.releasePort
        #endif
    }()

    static let keychainService: String = {
        #if DEBUG
        "dev.cliq.chauffeur.mobile.debug"
        #else
        "dev.cliq.chauffeur.mobile"
        #endif
    }()

    /// The session-link scheme this build answers to, matching the Mac build that exports
    /// `CHAUFFEUR_SESSION_URL` (registered as `$(CHAUFFEUR_URL_SCHEME)` in project.yml).
    static let urlScheme: String = {
        #if DEBUG
        "chauffeur-debug"
        #else
        "chauffeur"
        #endif
    }()

    /// Every paired Mac, in pairing order.
    private(set) var savedHosts: [SavedHost] = []
    /// The Mac this phone connects to, remembered across launches.
    private(set) var selectedHostID: UUID?
    var savedHost: SavedHost? { savedHosts.first { $0.hostID == selectedHostID } }
    private(set) var session: RemoteHostSession?
    /// Pairing and credential errors; connection errors come from `session.connectionState`.
    var connectError: String?
    private(set) var isPairing = false
    var path: [MobileRoute] = []
    /// Session IDs open as tabs on this device only.
    private(set) var openTabs: [UUID] = []
    private(set) var selectedTab: UUID?
    /// One controller per open tab, created lazily once the session is connected.
    private(set) var terminals: [UUID: RemoteSessionController] = [:]
    /// Sessions being resumed or restarted from this phone.
    private(set) var resumingSessions: Set<UUID> = []
    private(set) var keepAwakeMutationPending = false
    private(set) var keepAwakeMutationError: String?
    /// A session link waiting for a connection to the selected Mac (or for its inventory).
    private(set) var pendingSessionRoute: SessionLink?
    /// Plugin views the Mac offers for each session, loaded when its terminal opens.
    var pluginViews: [UUID: [PluginViewSummary]] = [:]
    @ObservationIgnored var networkSharingExpiry: Task<Void, Never>?
    /// Lets the screen lock again once agents stop making requests through the phone.
    @ObservationIgnored var screenAwakeReset: Task<Void, Never>?
    /// The background time iOS granted to keep serving agents' requests after the app left the foreground.
    @ObservationIgnored var backgroundGrace: (task: UIBackgroundTaskIdentifier, detach: Task<Void, Never>)?

    @ObservationIgnored let credentials: any CredentialStore
    @ObservationIgnored let makeTerminalAdapter: @MainActor () -> any TerminalEngineAdapter
    @ObservationIgnored private let makeJournal: (UUID) -> any PendingOperationJournal
    /// Where the selected Mac is remembered; `nil` keeps it for this model only.
    @ObservationIgnored let defaults: UserDefaults?
    private static let selectedHostKey = "chauffeur.remote.selectedHostID"
    private static let recentLaunchesKey = "chauffeur.remote.recentLaunches"
    private static let recentLaunchLimit = 10
    /// This phone's recent launches, keyed by Mac host ID.
    private var recentLaunchHistory: [String: [RecentLaunch]] = [:]
    @ObservationIgnored private var adapters: [UUID: any TerminalEngineAdapter] = [:]
    @ObservationIgnored private var previewInventory: InventorySnapshot?
    @ObservationIgnored private var previewConnectionState: HostConnectionState?

    init(
        credentials: any CredentialStore = FallbackCredentialStore(
            primary: KeychainCredentialStore(service: MobileAppModel.keychainService),
            fallback: FileCredentialStore()
        ),
        makeJournal: @escaping (UUID) -> any PendingOperationJournal = { UserDefaultsOperationJournal.forHost($0) },
        defaults: UserDefaults? = .standard,
        makeTerminalAdapter: @escaping @MainActor () -> any TerminalEngineAdapter
    ) {
        self.credentials = credentials
        self.makeJournal = makeJournal
        self.defaults = defaults
        self.makeTerminalAdapter = makeTerminalAdapter
        if let data = defaults?.data(forKey: Self.recentLaunchesKey),
           let history = try? JSONDecoder().decode([String: [RecentLaunch]].self, from: data) {
            recentLaunchHistory = history
        }
        do {
            savedHosts = try credentials.loadAll()
            let remembered = defaults?.string(forKey: Self.selectedHostKey).flatMap(UUID.init(uuidString:))
            selectedHostID = savedHosts.contains { $0.hostID == remembered } ? remembered : savedHosts.first?.hostID
            // Earlier builds paired one Mac and journaled its pending launches without a host.
            if let defaults, savedHosts.count == 1 { UserDefaultsOperationJournal.migrateSharedJournal(to: savedHosts[0].hostID, defaults: defaults) }
        } catch CredentialStoreError.keychain(let status) {
            connectError = "The keychain is unavailable (status \(String(status))). Pairing will work but may not be remembered."
        } catch {
            connectError = "The saved Mac could not be read. Pair again."
        }
    }

    /// The app's engine choice. `--fake-terminal` forces the fake engine for UI runs without SwiftTerm.
    static func defaultTerminalAdapterFactory(
        arguments: [String] = CommandLine.arguments
    ) -> @MainActor () -> any TerminalEngineAdapter {
        if arguments.contains("--fake-terminal") {
            return { FakeTerminalEngineAdapter() }
        }
        return { SwiftTermAdapter(appearance: TerminalAppearance(fontSize: 13, scrollbackLines: 5_000)) }
    }

    // MARK: - State read by the screens

    var connectionState: HostConnectionState {
        session?.connectionState ?? previewConnectionState ?? .disconnected
    }

    var isConnected: Bool {
        if case .connected = connectionState { return true }
        return false
    }

    var isConnecting: Bool {
        connectionState == .connecting
    }

    var inventory: InventorySnapshot? {
        session?.inventory ?? previewInventory
    }

    /// True while the inventory shown may no longer match the Mac.
    var inventoryIsStale: Bool {
        session?.inventoryIsStale ?? false
    }

    var hostName: String? {
        if case .connected(let info) = connectionState { return info.hostName }
        return inventory?.hostName ?? savedHost?.name
    }

    var keepAwakeIsSupported: Bool {
        if let session { return session.isKeepAwakeSupported }
        if case .connected(let host) = connectionState {
            return host.capabilities.contains(RemoteProtocol.keepAwake)
        }
        return false
    }

    var launchCoordinationIsSupported: Bool {
        if let session { return session.isLaunchCoordinationSupported }
        if case .connected(let host) = connectionState {
            return host.capabilities.contains(RemoteProtocol.launchCoordination)
        }
        return false
    }

    var documentsAreSupported: Bool {
        guard isConnected else { return false }
        return session?.isDocumentsSupported ?? false
    }

    var sessionResumeIsSupported: Bool {
        guard isConnected else { return false }
        return session?.isSessionResumeSupported ?? false
    }

    /// Opens the session's checkout for review; `nil` when the Mac can't show its changes.
    func review(of session: SessionSummary) -> WorktreeReview? {
        guard isConnected, self.session?.isWorktreeChangesSupported == true,
              let folder = inventory?.folder(session.folderID), folder.isRepository,
              let checkout = folder.checkouts.first(where: { $0.path == session.checkoutPath }), checkout.availability == .available else { return nil }
        return WorktreeReview(projectID: session.projectID, folderID: folder.id, path: checkout.path, name: Self.name(of: checkout)) { [weak self] request in
            guard let host = self?.session else { throw RemoteClientError.disconnected }
            return try await host.worktreeChanges(request)
        }
    }

    /// The branch the reviewed checkout is on now: an agent can switch it while it is being read.
    func name(of review: WorktreeReview) -> String {
        inventory?.folder(review.folderID)?.checkouts.first { $0.path == review.path }.map(Self.name(of:)) ?? review.name
    }

    private static func name(of checkout: CheckoutSummary) -> String {
        checkout.branch.isEmpty ? URL(fileURLWithPath: checkout.path).lastPathComponent : checkout.branch
    }

    var sessionRenameIsSupported: Bool {
        guard isConnected else { return false }
        return session?.isSessionRenameSupported ?? false
    }

    var groupCreationIsSupported: Bool {
        session?.isGroupCreationSupported ?? false
    }

    var projectSuspensionIsSupported: Bool {
        guard isConnected else { return false }
        if let session { return session.isProjectSuspensionSupported }
        if case .connected(let host) = connectionState { return host.capabilities.contains(RemoteProtocol.projectSuspension) }
        return false
    }

    @discardableResult
    func setKeepAwakeSettings(_ settings: KeepAwakeSettings) async -> Bool {
        guard let session, isConnected, !inventoryIsStale, !keepAwakeMutationPending else { return false }
        keepAwakeMutationPending = true
        keepAwakeMutationError = nil
        defer { keepAwakeMutationPending = false }
        do {
            try await session.setKeepAwakeSettings(settings)
            await session.refreshInventory()
            return true
        } catch let error as RemoteClientError {
            keepAwakeMutationError = error.userMessage
            await session.refreshInventory()
            return false
        } catch {
            keepAwakeMutationError = error.localizedDescription
            await session.refreshInventory()
            return false
        }
    }

    @discardableResult
    func setKeepAwakeTimer(until: Date?) async -> Bool {
        guard let session, isConnected, !inventoryIsStale, !keepAwakeMutationPending else { return false }
        keepAwakeMutationPending = true
        keepAwakeMutationError = nil
        defer { keepAwakeMutationPending = false }
        do {
            try await session.setKeepAwakeTimer(until: until)
            await session.refreshInventory()
            return true
        } catch let error as RemoteClientError {
            keepAwakeMutationError = error.userMessage
            await session.refreshInventory()
            return false
        } catch {
            keepAwakeMutationError = error.localizedDescription
            await session.refreshInventory()
            return false
        }
    }

    // MARK: - Files

    var fileUploadIsSupported: Bool { isConnected && session?.isFileUploadSupported == true }

    /// Sends a file to the connected Mac and returns the path it was saved at.
    func uploadFile(_ data: Data, filename: String, progress: @MainActor (Double) -> Void) async throws -> String {
        guard let session, isConnected else { throw RemoteClientError.disconnected }
        return try await session.uploadFile(data, filename: filename, progress: progress)
    }

    // MARK: - Connection

    /// Connects to the selected Mac. `RemoteHostSession.connect()` reconciles pending launches and
    /// refreshes the inventory before returning.
    func connect() async {
        guard let savedHost else {
            connectError = "Pair this iPhone with your Mac first."
            return
        }
        connectError = nil
        if let session, session.savedHost.hostID != savedHost.hostID { replaceSession() }
        let isNew = self.session == nil
        let session = self.session ?? RemoteHostSession(host: savedHost, journal: makeJournal(savedHost.hostID))
        self.session = session
        // After `self.session` is set: the expiry timer reads it.
        if isNew {
            restoreNetworkSharing(on: session)
            session.onDeviceRequest = { [weak self] in self?.noteDeviceRequest() }
            let hostID = savedHost.hostID
            session.onAddressesLearned = { [weak self] in self?.learnAddresses($0, for: hostID) }
        }
        let wasConnected = isConnected
        await session.connect()
        guard case .connected = session.connectionState else { return }
        if !wasConnected {
            // Controllers are bound to the previous connection; rebuild them on the new one.
            terminals.removeAll()
        }
        if path.isEmpty {
            path = [.sessions]
        }
        // A link that arrived before (or while) connecting is opened now.
        await processPendingSessionRoute()
        await attachSelectedTerminalIfNeeded()
    }

    /// Pairs with the code shown on the Mac, saves the result, and connects.
    func pair(host: String, port: Int, code: String) async {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            connectError = "Enter your Mac's address."
            return
        }
        isPairing = true
        defer { isPairing = false }
        connectError = nil
        do {
            let paired = try await PairingClient.pair(
                host: trimmed,
                pairingPort: port + 1,
                code: code,
                deviceName: UIDevice.current.name
            )
            try credentials.save(paired)
            savedHosts = try credentials.loadAll()
            // A re-paired Mac keeps its ID but has a new device token.
            replaceSession()
            select(paired.hostID)
            await connect()
        } catch let error as RemoteClientError {
            connectError = error.userMessage
        } catch {
            connectError = String(describing: error)
        }
    }

    /// Chooses the Mac to connect to, closing the connection and tabs of the previous one.
    func select(_ hostID: UUID) {
        guard hostID != selectedHostID, savedHosts.contains(where: { $0.hostID == hostID }) else { return }
        replaceSession()
        pendingTerminalPush = nil
        path = []
        connectError = nil
        // A pending link is only ever resolved against the Mac that was selected when it arrived.
        pendingSessionRoute = nil
        selectedHostID = hostID
        defaults?.set(hostID.uuidString, forKey: Self.selectedHostKey)
    }

    /// Selects a paired Mac and connects to it.
    func connect(to hostID: UUID) async {
        select(hostID)
        await connect()
    }

    /// Saves the addresses a Mac reported into its stored credentials, so the next launch can reach
    /// it through another interface. Merges into what is stored now, never into an older copy, so a
    /// re-pairing that raced the report keeps its new token.
    func learnAddresses(_ reported: [String], for hostID: UUID) {
        guard let stored = savedHosts.first(where: { $0.hostID == hostID }) else { return }
        let learned = stored.learning(reported)
        guard learned != stored else { return }
        do {
            try credentials.save(learned)
            savedHosts = try credentials.loadAll()
        } catch {
            // The addresses are still used for this launch; they are learned again next time.
        }
    }

    /// Removes a paired Mac and its credentials; the Mac keeps its own device record.
    func forget(_ hostID: UUID) {
        if hostID == selectedHostID {
            replaceSession()
            pendingTerminalPush = nil
            path = []
            pendingSessionRoute = nil
            selectedHostID = nil
            defaults?.removeObject(forKey: Self.selectedHostKey)
        }
        do {
            try credentials.remove(hostID: hostID)
            savedHosts.removeAll { $0.hostID == hostID }
            connectError = nil
        } catch {
            connectError = "The saved Mac could not be removed: \(error)"
        }
    }

    func disconnect() {
        session?.disconnect()
    }

    func refreshInventory() async {
        await session?.refreshInventory()
    }

    // MARK: - Session links

    /// Opens a `chauffeur://session/<project>/<session>` link (for example from Claude Monitor).
    /// Links that don't parse for this build's scheme are ignored. While disconnected the link
    /// waits and a saved Mac is connected; `connect()` opens it once connected.
    @discardableResult
    func openSessionURL(_ url: URL) -> Task<Void, Never>? {
        guard let route = SessionLink(url: url, scheme: Self.urlScheme) else { return nil }
        pendingSessionRoute = route
        if isConnected {
            return Task { await processPendingSessionRoute() }
        }
        // An in-flight connect picks the link up when it finishes.
        guard savedHost != nil, !isConnecting else { return nil }
        return Task { await connect() }
    }

    /// Opens the pending link's terminal when the selected Mac reports the session, refreshing
    /// the inventory once in case it just launched. Otherwise drops the link with a message.
    func processPendingSessionRoute() async {
        guard isConnected, let route = pendingSessionRoute else { return }
        if !Self.inventory(inventory, contains: route), let session {
            await session.refreshInventory()
        }
        // Another link, a Mac switch, or a disconnect may have happened during the refresh.
        guard isConnected, pendingSessionRoute == route else { return }
        pendingSessionRoute = nil
        guard Self.inventory(inventory, contains: route) else {
            // Like the Mac, fall back to the list, which shows the message.
            connectError = "That session is no longer available on \(hostName ?? "this Mac")."
            Self.dismissKeyboard()
            pendingTerminalPush = nil
            Self.afterClosingSearch { [self] in path = [.sessions] }
            return
        }
        connectError = nil
        openSession(route.sessionID)
    }

    private static func inventory(_ inventory: InventorySnapshot?, contains route: SessionLink) -> Bool {
        inventory?.session(route.sessionID)?.projectID == route.projectID
    }

    // MARK: - App lifecycle

    /// Detaches the visible terminal so the Mac can hand it to another client; the connection stays.
    /// While its agent shares this phone's network, the terminal (and with it, control) stays attached for the
    /// background time iOS grants, so a short trip away from the app doesn't cut the agent off.
    func handleBackground() {
        guard let id = selectedTab, let controller = terminals[id] else { return }
        if sharesNetwork(with: id), startBackgroundGrace() { return }
        Task { await controller.detach() }
    }

    /// Reconnects if the connection dropped, then restores the visible terminal: a controller we
    /// detached ourselves is attached again; one that lost its stream reattaches through
    /// `handleForeground()`; one that lost control stays put until the user takes control.
    func handleForeground() async {
        endBackgroundGrace(detach: false)
        guard session != nil else { return }
        switch connectionState {
        case .connecting:
            return
        case .disconnected, .unavailable:
            await connect()
            return
        case .connected:
            // The socket may have died while the app was suspended without any close event.
            if let session, await !session.verifyConnection() {
                await connect()
                return
            }
        }
        guard let id = selectedTab, let controller = terminals[id] else { return }
        await controller.handleForeground()
        if case .idle = controller.state, path.contains(.terminal) {
            await controller.attach(takeControl: false)
        }
    }

    // MARK: - Tabs

    func openSession(_ id: UUID) {
        if !openTabs.contains(id) {
            openTabs.append(id)
        }
        // A keyboard left up by the launch form would otherwise cover the terminal: the terminal only
        // learns the keyboard's height from frame changes that happen while it is on screen.
        Self.dismissKeyboard()
        selectTab(id)
        // A newer open replaces a terminal push still waiting below.
        pendingTerminalPush = nil
        if let terminal = path.firstIndex(of: .terminal) {
            // Already in the stack: only pops, which go through in one change.
            if terminal < path.count - 1 {
                path = Array(path[...terminal])
            }
            retryAttachAfterTransition()
            return
        }
        guard path.count > 1 else {
            path = [.sessions, .terminal]
            retryAttachAfterTransition()
            return
        }
        // From deeper in the stack (the new-session steps), drop back to the list without animation
        // first, then push the terminal once that has landed.
        let push = UUID()
        pendingTerminalPush = push
        Self.afterClosingSearch { [self] in
            guard pendingTerminalPush == push else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { path = [.sessions] }
            Task {
                try? await Task.sleep(for: .milliseconds(Self.terminalPushDelayMilliseconds))
                // A Mac switch, a link or another tap may have moved on in the meantime.
                guard pendingTerminalPush == push, path == [.sessions], selectedTab == id else { return }
                pendingTerminalPush = nil
                path.append(.terminal)
                retryAttachAfterTransition()
                await attachSelectedTerminalIfNeeded()
            }
        }
    }

    /// Set while `openSession` waits to push the terminal over the session list; anything that
    /// navigates elsewhere in the meantime clears it.
    @ObservationIgnored private var pendingTerminalPush: UUID?

    /// The pause between dropping a deep stack back to the session list and pushing the terminal.
    static let terminalPushDelayMilliseconds = 80

    /// Retries the attach once the navigation transition has settled, so the terminal view is in a
    /// window and can take focus; a no-op when an earlier attempt already attached.
    private func retryAttachAfterTransition() {
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            await attachSelectedTerminalIfNeeded()
        }
    }

    static func dismissKeyboard() {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows { window.endEditing(true) }
        }
    }

    /// Runs `change` once no screen in the stack has a search open; right away when none has.
    /// Picking a search result pushes over the search without ending it, and on iOS 26 UIKit ignores
    /// a stack change that removes a screen still presenting one: the old screens then stay behind,
    /// blank, under the new one. The search counts as presented until its dismissal completes.
    private static func afterClosingSearch(_ change: @escaping () -> Void) {
        func search(in controller: UIViewController) -> UISearchController? {
            if let search = controller.presentedViewController as? UISearchController { return search }
            return controller.children.lazy.compactMap { search(in: $0) }.first
        }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard let open = windows.lazy.compactMap({ $0.rootViewController.flatMap { search(in: $0) } }).first else {
            change()
            return
        }
        open.dismiss(animated: false, completion: change)
    }

    /// Switching detaches the previous tab and attaches the new one; processes keep running.
    func selectTab(_ id: UUID) {
        guard selectedTab != id else { return }
        let previous = selectedTab.flatMap { terminals[$0] }
        selectedTab = id
        Task {
            if let previous {
                await previous.detach()
            }
            await attachSelectedTerminalIfNeeded()
        }
    }

    func closeTab(_ id: UUID) {
        guard let index = openTabs.firstIndex(of: id) else { return }
        openTabs.remove(at: index)
        let controller = terminals.removeValue(forKey: id)
        let adapter = adapters.removeValue(forKey: id)
        Task {
            await controller?.detach()
            adapter?.dispose()
        }
        if selectedTab == id {
            selectedTab = nil
            if let next = openTabs.indices.contains(index) ? openTabs[index] : openTabs.last {
                selectTab(next)
            }
        }
    }

    // MARK: - Terminals

    /// The engine adapter for a tab. Safe to call from a view body: it never touches observed state.
    func adapter(for sessionID: UUID) -> any TerminalEngineAdapter {
        if let adapter = adapters[sessionID] {
            return adapter
        }
        let adapter = makeTerminalAdapter()
        adapters[sessionID] = adapter
        return adapter
    }

    /// The controller for a tab, created on the current connection. Nil while disconnected.
    func terminal(for sessionID: UUID) -> RemoteSessionController? {
        if let existing = terminals[sessionID] {
            return existing
        }
        guard let session, isConnected else { return nil }
        let adapter = adapter(for: sessionID)
        guard let controller = try? session.makeTerminal(sessionID: sessionID, adapter: adapter) else { return nil }
        controller.onClipboardCopy = { text in
            UIPasteboard.general.string = text
        }
        controller.onOpenLink = { link in
            guard let url = URL(string: link) else { return }
            UIApplication.shared.open(url)
        }
        controller.onOpenFile = { [weak self] path in
            self?.path.append(.document(sessionID: sessionID, path: path))
        }
        terminals[sessionID] = controller
        return controller
    }

    /// Attaches the selected tab when the terminal screen is open and the tab is not attached yet.
    func attachSelectedTerminalIfNeeded() async {
        guard path.contains(.terminal), let id = selectedTab, let controller = terminal(for: id) else { return }
        if case .idle = controller.state {
            await controller.attach(takeControl: false)
        }
        if case .attached = controller.state, selectedTab == id {
            adapter(for: id).focus()
        }
    }

    /// "Reconnect" on the terminal banner: restores the connection first when it dropped.
    func retryTerminal(_ sessionID: UUID) async {
        if !isConnected {
            await connect()
        } else if let session, await !session.verifyConnection() {
            await connect()
        }
        guard isConnected, let controller = terminal(for: sessionID) else { return }
        switch controller.state {
        case .idle, .disconnected:
            await controller.attach(takeControl: false)
        case .attaching, .attached, .controlLost, .ended:
            break
        }
    }

    /// Resumes an ended agent's conversation, or with `restart` quits a running agent and resumes
    /// it. Its old terminal ended with the process, so the tab attaches the new one.
    func resumeSession(_ sessionID: UUID, restart: Bool) async throws {
        guard let session else { throw RemoteClientError.disconnected }
        guard resumingSessions.insert(sessionID).inserted else { return }
        defer { resumingSessions.remove(sessionID) }
        do { try await session.resumeSession(sessionID, restart: restart) }
        catch {
            // A request that timed out may still have resumed the agent.
            await reattachIfResumed(sessionID)
            throw error
        }
        await reattachIfResumed(sessionID)
    }

    func renameSession(_ sessionID: UUID, title: String) async throws {
        guard let session else { throw RemoteClientError.disconnected }
        try await session.renameSession(sessionID, title: title)
    }

    /// Replaces a tab's ended terminal once its session runs again, resumed here or on the Mac:
    /// the old one ended with the previous process and never attaches again.
    func reattachIfResumed(_ sessionID: UUID) async {
        guard self.session(sessionID)?.state.isLive == true, let ended = terminals[sessionID], case .ended = ended.state else { return }
        terminals.removeValue(forKey: sessionID)
        await ended.detach()
        await attachSelectedTerminalIfNeeded()
    }

    /// Explicit user action only.
    func takeControl(of sessionID: UUID) async {
        await terminals[sessionID]?.takeControl()
    }

    // MARK: - Launch

    func worktreeBranches(projectID: UUID, folderID: UUID) async throws -> [WorktreeBranchOption] {
        guard let session else { throw RemoteClientError.disconnected }
        return try await session.worktreeBranches(projectID: projectID, folderID: folderID)
    }

    func previewWorktree(projectID: UUID, folderID: UUID, branch: String) async throws -> String {
        guard let session else { throw RemoteClientError.disconnected }
        return try await session.previewWorktree(projectID: projectID, folderID: folderID, branch: branch)
    }

    func resolveTicket(projectID: UUID, folderID: UUID, text: String) async throws -> TicketSuggestion? {
        guard let session else { throw RemoteClientError.disconnected }
        return try await session.resolveTicket(projectID: projectID, folderID: folderID, text: text)
    }

    func createGroup(projectID: UUID, name: String) async throws -> GroupSummary {
        guard let session else { throw RemoteClientError.disconnected }
        return try await session.createGroup(projectID: projectID, name: name)
    }

    // MARK: - Project suspension

    func suspendPlan(projectID: UUID) async throws -> RemoteSuspendPlan {
        guard let session else { throw RemoteClientError.disconnected }
        return try await session.suspendPlan(projectID: projectID)
    }

    func suspendProject(_ plan: RemoteSuspendPlan) async throws {
        guard let session else { throw RemoteClientError.disconnected }
        try await session.suspendProject(plan)
    }

    func restoreProject(_ projectID: UUID, sessionIDs: [UUID], shownSessionIDs: [UUID]) async throws -> RemoteRestoreResult {
        guard let session else { throw RemoteClientError.disconnected }
        return try await session.restoreProject(projectID, sessionIDs: sessionIDs, shownSessionIDs: shownSessionIDs)
    }

    /// Sends the launch and, on completion, opens the new session as the selected tab.
    func launch(_ request: LaunchOperationRequest) async -> LaunchOutcome {
        guard let session, isConnected else {
            return .failed(message: RemoteClientError.disconnected.userMessage, worktreeCreated: false)
        }
        do {
            let status = try await session.launch(request)
            switch status.phase {
            case .completed:
                guard let sessionID = status.sessionID else {
                    return .failed(message: "The Mac reported success without a session.", worktreeCreated: status.worktreeID != nil)
                }
                await session.refreshInventory()
                if let launched = inventory?.session(sessionID) {
                    recordRecentLaunch(projectID: launched.projectID, folderID: launched.folderID, checkoutPath: launched.checkoutPath)
                }
                openSession(sessionID)
                return .launched(sessionID: sessionID)
            case .failed:
                var message = status.error?.message ?? "The launch failed."
                if status.error?.code == "project_suspended" {
                    // With a Mac that reports suspension, the refreshed inventory swaps this step for the restore.
                    await session.refreshInventory()
                    if !projectSuspensionIsSupported { message += " Restore it on your Mac, or update Chauffeur there to restore it from this device." }
                }
                return .failed(message: message, worktreeCreated: status.worktreeID != nil)
            case .creatingWorktree, .worktreeReady, .launching:
                return .failed(message: "The launch is still running on the Mac. Retry to check its result.", worktreeCreated: status.worktreeID != nil)
            }
        } catch let error as RemoteClientError {
            return .failed(message: error.userMessage, worktreeCreated: false)
        } catch {
            return .failed(message: String(describing: error), worktreeCreated: false)
        }
    }

    // MARK: - Worktree removal requests

    /// Agents waiting for the user to let them remove their own worktree. Empty while the inventory
    /// may be out of date, so a request answered elsewhere or already gone isn't asked about.
    var worktreeRemovalRequests: [WorktreeRemovalRequest] {
        guard isConnected, !inventoryIsStale else { return [] }
        return inventory?.worktreeRemovalRequests ?? []
    }

    func answerWorktreeRemoval(_ request: WorktreeRemovalRequest, approve: Bool) async throws {
        guard let session else {
            if previewInventory != nil { return }
            throw RemoteClientError.disconnected
        }
        try await session.answerWorktreeRemoval(request.id, approve: approve)
    }

    // MARK: - Lookups

    /// Sessions the runtime reports as live, including ones waiting for input.
    var liveSessions: [SessionSummary] {
        inventory?.sessions.filter { $0.state.isLive } ?? []
    }

    func session(_ id: UUID) -> SessionSummary? {
        inventory?.session(id)
    }

    /// A suspended project's sessions, oldest first; empty when the project isn't suspended.
    func suspendedSessions(projectID: UUID) -> [SessionSummary] {
        inventory?.sessions.filter { $0.projectID == projectID && $0.suspendedAt != nil && !$0.state.isLive } ?? []
    }

    func isSuspended(projectID: UUID) -> Bool {
        inventory?.sessions.contains { $0.projectID == projectID && $0.suspendedAt != nil } ?? false
    }

    /// Projects waiting for a restore, in the inventory's order.
    var suspendedProjects: [ProjectSummary] {
        inventory?.projects.filter { !$0.archived && isSuspended(projectID: $0.id) } ?? []
    }

    var selectedSession: SessionSummary? {
        selectedTab.flatMap(session)
    }

    func location(of session: SessionSummary) -> LaunchLocation {
        LaunchLocation(projectID: session.projectID, folderID: session.folderID, checkout: .existing(path: session.checkoutPath))
    }

    // MARK: - New session

    /// The first new-session screen, skipping each step that has a single choice: one
    /// project goes to its repositories, one repository to its checkouts, and a plain
    /// folder with one checkout straight to Launch. Applied when pushing, so a skipped
    /// screen never sits in the back stack.
    func newSessionRoute(projectID: UUID? = nil, folderID: UUID? = nil) -> MobileRoute {
        let projects = inventory?.projects.filter { !$0.archived } ?? []
        let project = projectID.flatMap { id in projects.first { $0.id == id } } ?? (projects.count == 1 ? projects.first : nil)
        guard let project else { return .newSession }
        // The Mac refuses launches in a suspended project; offer its restore instead.
        if isSuspended(projectID: project.id) { return .restoreProject(projectID: project.id) }
        let folder = folderID.flatMap { id in project.folders.first { $0.id == id } } ?? (project.folders.count == 1 ? project.folders.first : nil)
        guard let folder, folder.availability == .available else { return .repository(projectID: project.id) }
        let checkouts = folder.checkouts.filter { $0.availability == .available }
        if !folder.isRepository, checkouts.count == 1 {
            return .launch(LaunchLocation(projectID: project.id, folderID: folder.id, checkout: .existing(path: checkouts[0].path)))
        }
        return .checkout(projectID: project.id, folderID: folder.id)
    }

    func startNewSession(projectID: UUID? = nil) {
        path.append(newSessionRoute(projectID: projectID))
    }

    /// Checkouts launched in most recently, from this phone's launches and the Mac's sessions,
    /// one per checkout, leaving out any the inventory no longer offers.
    func recentLocations(limit: Int = 4) -> [LaunchLocation] {
        guard let inventory else { return [] }
        let launched = recentLaunches.map { ($0.projectID, $0.folderID, $0.checkoutPath, $0.date) }
        let sessions = inventory.sessions.map { ($0.projectID, $0.folderID, $0.checkoutPath, $0.createdAt) }
        var seen = Set<String>()
        var locations: [LaunchLocation] = []
        for (projectID, folderID, path, _) in (launched + sessions).sorted(by: { $0.3 > $1.3 }) where seen.insert(path).inserted {
            guard let project = inventory.project(projectID), !project.archived, !isSuspended(projectID: projectID),
                  let folder = project.folders.first(where: { $0.id == folderID }), folder.availability == .available,
                  folder.checkouts.contains(where: { $0.path == path && $0.availability == .available }) else { continue }
            locations.append(LaunchLocation(projectID: projectID, folderID: folderID, checkout: .existing(path: path)))
            if locations.count == limit { break }
        }
        return locations
    }

    /// Remembers a launch on this phone, per Mac, for `recentLocations`.
    func recordRecentLaunch(projectID: UUID, folderID: UUID, checkoutPath: String, date: Date = Date()) {
        guard let hostID = selectedHostID else { return }
        var launches = recentLaunchHistory[hostID.uuidString] ?? []
        launches.removeAll { $0.checkoutPath == checkoutPath }
        launches.insert(RecentLaunch(projectID: projectID, folderID: folderID, checkoutPath: checkoutPath, date: date), at: 0)
        recentLaunchHistory[hostID.uuidString] = Array(launches.prefix(Self.recentLaunchLimit))
        if let data = try? JSONEncoder().encode(recentLaunchHistory) {
            defaults?.set(data, forKey: Self.recentLaunchesKey)
        }
    }

    private var recentLaunches: [RecentLaunch] {
        selectedHostID.flatMap { recentLaunchHistory[$0.uuidString] } ?? []
    }

    func liveSessionCount(checkoutPath: String) -> Int {
        liveSessions.count { $0.checkoutPath == checkoutPath }
    }

    func liveSessionCount(folderID: UUID) -> Int {
        liveSessions.count { $0.folderID == folderID }
    }

    func liveSessionCount(projectID: UUID) -> Int {
        liveSessions.count { $0.projectID == projectID }
    }

    // MARK: - Private

    private func replaceSession() {
        session?.disconnect()
        tearDownTerminals()
        session = nil
        pluginViews = [:]
    }

    private func tearDownTerminals() {
        let controllers = Array(terminals.values)
        let engines = Array(adapters.values)
        terminals.removeAll()
        adapters.removeAll()
        openTabs.removeAll()
        selectedTab = nil
        Task {
            for controller in controllers {
                await controller.detach()
            }
            for engine in engines {
                engine.dispose()
            }
        }
    }

    // MARK: - Preview fixture

    /// A model for `#Preview`s: a saved Mac with fixture inventory and no live connection.
    static func preview(connected: Bool = true) -> MobileAppModel {
        let host = fixtureHost()
        let model = MobileAppModel(
            credentials: InMemoryCredentialStore(hosts: [host]),
            makeJournal: { _ in InMemoryOperationJournal() },
            defaults: nil,
            makeTerminalAdapter: { FakeTerminalEngineAdapter() }
        )
        model.previewInventory = fixtureInventory(hostName: host.name)
        if connected {
            model.previewConnectionState = .connected(HostInfo(
                hostID: host.hostID,
                hostName: host.name,
                runtimeVersion: "0.1",
                build: "debug",
                protocolVersion: RemoteProtocol.version,
                capabilities: RemoteProtocol.capabilities
            ))
            model.path = [.sessions]
        }
        let sessions = model.inventory?.sessions ?? []
        model.openTabs = sessions.prefix(2).map(\.id)
        model.selectedTab = model.openTabs.first
        return model
    }

    /// Lists an agent asking to remove its own worktree, for checking the prompt without a Mac.
    func addPreviewWorktreeRemovalRequest() {
        guard var inventory = previewInventory, let session = inventory.sessions.first(where: { $0.worktreeID != nil && $0.state.isLive }) else { return }
        inventory.worktreeRemovalRequests = [WorktreeRemovalRequest(
            sessionID: session.id, sessionTitle: session.title, worktreeID: session.worktreeID!, path: session.checkoutPath, branch: session.branch,
            branchOutcome: session.branch.map { "Branch \($0) is kept, unless another local branch holds its commits." },
            lost: ["2 uncommitted files", "1 commit not pushed"]
        )]
        previewInventory = inventory
    }

    static func fixtureHost() -> SavedHost {
        SavedHost(
            hostID: UUID(),
            name: "Leo's Mac",
            host: "leos-mac.local",
            port: defaultPort,
            remoteAccessKey: Data(repeating: 0x42, count: 32),
            deviceID: UUID(),
            deviceToken: "preview-token",
            pairedAt: Date()
        )
    }

    /// Three projects: the first files two repositories under nested sidebar groups beside an
    /// ungrouped site repository, with sessions across four checkouts; Notes has no sessions; and
    /// Research is suspended, one of its sessions after a failed restore.
    static func fixtureInventory(hostName: String) -> InventorySnapshot {
        let chauffeurProject = UUID()
        let chauffeurFolder = UUID()
        let mobileWorktree = UUID()
        let notesProject = UUID()
        let notesFolder = UUID()
        let mainPath = "/Users/leo/Chauffeur"
        let mobilePath = "/Users/leo/Chauffeur/.worktrees/feature-mobile"
        let siteFolder = UUID()
        let cliFolder = UUID()
        let cliPath = "/Users/leo/chauffeur-cli"
        let sitePath = "/Users/leo/chauffeur-site"
        let sitePreviewPath = "/Users/leo/.chauffeur/worktrees/site-preview"
        let notesPath = "/Users/leo/Documents/notes"
        let researchProject = UUID()
        let researchFolder = UUID()
        let researchPath = "/Users/leo/research"
        let now = Date()

        let codexPreset = PresetSummary(id: UUID(), name: "Codex · Personal", kind: .codex)
        let claudePreset = PresetSummary(id: UUID(), name: "Claude · Personal", kind: .claude)
        let defaultGroup = GroupSummary(id: UUID(), name: "Default", isDefault: true)
        let reviewGroup = GroupSummary(id: UUID(), name: "Review")
        let workGroup = RepositoryGroupSummary(id: UUID(), name: "Work")
        let appsGroup = RepositoryGroupSummary(id: UUID(), name: "Apps", parentID: workGroup.id)

        return InventorySnapshot(
            revision: 1,
            hostName: hostName,
            projects: [
                ProjectSummary(
                    id: chauffeurProject,
                    name: "Chauffeur",
                    groups: [defaultGroup, reviewGroup],
                    presets: [codexPreset, claudePreset],
                    folders: [
                        FolderSummary(
                            id: chauffeurFolder,
                            name: "Chauffeur",
                            path: mainPath,
                            isRepository: true,
                            inventoryReady: true,
                            availability: .available,
                            checkouts: [
                                CheckoutSummary(kind: .main, branch: "main", path: mainPath, availability: .available),
                                CheckoutSummary(kind: .worktree, worktreeID: mobileWorktree, branch: "feature/mobile", path: mobilePath, availability: .available, managed: true)
                            ],
                            repositoryGroupID: appsGroup.id
                        ),
                        FolderSummary(
                            id: cliFolder,
                            name: "chauffeur-cli",
                            path: cliPath,
                            isRepository: true,
                            inventoryReady: true,
                            availability: .available,
                            checkouts: [
                                CheckoutSummary(kind: .main, branch: "main", path: cliPath, availability: .available)
                            ],
                            repositoryGroupID: appsGroup.id
                        ),
                        FolderSummary(
                            id: siteFolder,
                            name: "chauffeur-site",
                            path: sitePath,
                            isRepository: true,
                            inventoryReady: true,
                            availability: .available,
                            checkouts: [
                                CheckoutSummary(kind: .main, branch: "main", path: sitePath, availability: .available),
                                CheckoutSummary(kind: .worktree, worktreeID: UUID(), branch: "copy/pricing-page", path: sitePreviewPath, availability: .available, managed: true)
                            ]
                        )
                    ],
                    repositoryGroups: [workGroup, appsGroup]
                ),
                ProjectSummary(
                    id: notesProject,
                    name: "Notes",
                    groups: [GroupSummary(id: UUID(), name: "Default", isDefault: true)],
                    presets: [claudePreset],
                    folders: [
                        FolderSummary(
                            id: notesFolder,
                            name: "notes",
                            path: notesPath,
                            isRepository: false,
                            inventoryReady: true,
                            availability: .available,
                            checkouts: [
                                CheckoutSummary(kind: .main, branch: "folder", path: notesPath, availability: .available)
                            ]
                        )
                    ]
                ),
                ProjectSummary(
                    id: researchProject,
                    name: "Research",
                    groups: [GroupSummary(id: UUID(), name: "Default", isDefault: true)],
                    presets: [codexPreset, claudePreset],
                    folders: [
                        FolderSummary(
                            id: researchFolder,
                            name: "research",
                            path: researchPath,
                            isRepository: true,
                            inventoryReady: true,
                            availability: .available,
                            checkouts: [
                                CheckoutSummary(kind: .main, branch: "main", path: researchPath, availability: .available)
                            ]
                        )
                    ]
                )
            ],
            sessions: [
                SessionSummary(
                    id: UUID(), projectID: chauffeurProject, folderID: chauffeurFolder, worktreeID: mobileWorktree,
                    title: "Mobile remote", kind: .codex, state: .needsAttention, needsAttention: true,
                    branch: "feature/mobile", checkoutPath: mobilePath, attached: true, createdAt: now, updatedAt: now
                ),
                SessionSummary(
                    id: UUID(), projectID: chauffeurProject, folderID: chauffeurFolder, worktreeID: mobileWorktree,
                    title: "Review protocol", kind: .claude, state: .running,
                    branch: "feature/mobile", checkoutPath: mobilePath, createdAt: now, updatedAt: now
                ),
                SessionSummary(
                    id: UUID(), projectID: chauffeurProject, folderID: chauffeurFolder,
                    title: "Shell", kind: .shell, state: .running,
                    branch: "main", checkoutPath: mainPath, createdAt: now, updatedAt: now
                ),
                SessionSummary(
                    id: UUID(), projectID: chauffeurProject, folderID: cliFolder,
                    title: "Add a JSON output flag", kind: .codex, state: .running,
                    branch: "main", checkoutPath: cliPath, createdAt: now, updatedAt: now
                ),
                SessionSummary(
                    id: UUID(), projectID: chauffeurProject, folderID: siteFolder,
                    title: "Rewrite the pricing page copy for the launch announcement", kind: .claude, state: .turnFinished,
                    branch: "copy/pricing-page", checkoutPath: sitePreviewPath, createdAt: now, updatedAt: now
                ),
                SessionSummary(
                    id: UUID(), projectID: chauffeurProject, folderID: chauffeurFolder,
                    title: "Old run", kind: .codex, state: .exited,
                    branch: "main", checkoutPath: mainPath, createdAt: now, updatedAt: now
                ),
                SessionSummary(
                    id: UUID(), projectID: researchProject, folderID: researchFolder,
                    title: "Summarize the benchmark results", kind: .claude, state: .exited,
                    branch: "main", checkoutPath: researchPath, createdAt: now, updatedAt: now,
                    suspendedAt: now.addingTimeInterval(-3 * 60 * 60)
                ),
                SessionSummary(
                    id: UUID(), projectID: researchProject, folderID: researchFolder,
                    title: "Port the loader to async", kind: .codex, state: .exited,
                    branch: "main", checkoutPath: researchPath, createdAt: now, updatedAt: now,
                    suspendedAt: now.addingTimeInterval(-3 * 60 * 60),
                    restoreError: "The checkout has a session starting in it"
                )
            ],
            generatedAt: now,
            keepAwake: KeepAwakeStatus(
                settings: KeepAwakeSettings(automatic: true, waitingMinutes: 30),
                manualUntil: now.addingTimeInterval(2 * 60 * 60),
                qualifyingAgents: 2,
                assertionHeld: true,
                error: nil
            )
        )
    }
}
