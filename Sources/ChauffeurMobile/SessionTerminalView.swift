import SwiftUI
import UIKit
import ChauffeurRemoteProtocol
import ChauffeurRemoteClient
import ChauffeurTerminalInterface
import ChauffeurTerminalTesting

/// 03 / Terminal for the session picked in the list, with 03b (connection lost) as a banner. Taking control is immediate:
/// the other side loses input but the session keeps running, so there is nothing worth confirming.
///
/// The key bar sits below the surface and the screen lifts both above the keyboard itself, so the
/// surface shrinks when the keyboard appears and the engine reports the new cell size itself.
/// SwiftUI's own keyboard avoidance is off here: the terminal takes focus while the navigation push
/// is still animating, and SwiftUI never applied that keyboard's inset, leaving it over the terminal.
struct SessionTerminalView: View {
    var model: MobileAppModel
    @State private var keyboardOverlap: CGFloat = 0
    @State private var confirmingRestart: SessionSummary?
    @State private var resumeFailure: String?
    @State private var renaming: SessionSummary?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 0) {
            if let sessionID = model.selectedTab {
                let adapter = model.adapter(for: sessionID)
                let controller = model.terminals[sessionID]

                banner(for: sessionID, controller: controller)

                TerminalSurface(adapter: adapter)
                    .id(sessionID)
                    .overlay(alignment: .topLeading) {
                        if let fake = adapter as? FakeTerminalEngineAdapter {
                            FakeTerminalScreen(text: fake.screenText)
                        }
                    }
                    .opacity(isInputEnabled(controller) ? 1 : 0.6)
                    .accessibilityIdentifier("terminal-surface")
                Divider()
                KeyAccessoryBar(adapter: adapter, model: model)
                    .disabled(!isInputEnabled(controller))
            } else {
                ContentUnavailableView {
                    Label("No session open", systemImage: "terminal")
                } description: {
                    Text("Choose a session from the list.")
                } actions: {
                    Button("Show Sessions") { model.path = [.sessions] }
                }
                .frame(maxHeight: .infinity)
            }
        }
        .padding(.bottom, keyboardOverlap)
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            updateKeyboardOverlap(note)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { note in
            updateKeyboardOverlap(note, hidden: true)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(projectName)
                        .font(.headline)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let sessionID = model.selectedTab, model.sharesNetwork(with: sessionID) {
                ToolbarItem(placement: .topBarTrailing) {
                    // Agents in this session can make requests through the phone; the log shows which.
                    Button("Network Sharing", systemImage: "antenna.radiowaves.left.and.right") {
                        model.path.append(.networkLog)
                    }
                    .tint(.orange)
                    .accessibilityIdentifier("terminal-network-sharing")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu("More", systemImage: "ellipsis.circle") {
                    Button("Take control here", systemImage: "hand.raised") {
                        takeControl()
                    }
                    .disabled(model.selectedTab == nil || !model.isConnected)
                    if let sessionID = model.selectedTab {
                        Button("Progress", systemImage: "chart.bar.xaxis") {
                            model.path.append(.progress(sessionID: sessionID))
                        }
                        .accessibilityIdentifier("terminal-progress")
                        if let session = model.session(sessionID), let review = model.review(of: session) {
                            Button("Changes", systemImage: "arrow.triangle.pull") {
                                model.path.append(.changes(review))
                            }
                            .accessibilityIdentifier("terminal-changes")
                        }
                        if model.documentsAreSupported {
                            Button("Documents", systemImage: "doc.text") {
                                model.path.append(.documents(sessionID: sessionID))
                            }
                            .accessibilityIdentifier("terminal-documents")
                        }
                        if let views = model.pluginViews[sessionID], !views.isEmpty, model.pluginsAreSupported {
                            Section {
                                ForEach(views) { view in
                                    Button(view.title, systemImage: "puzzlepiece.extension") {
                                        model.path.append(.pluginView(sessionID: sessionID, view: view))
                                    }
                                    .accessibilityIdentifier("terminal-plugin-\(view.id)")
                                }
                            }
                        }
                        if model.sessionRenameIsSupported, let session = model.session(sessionID) {
                            Button("Rename…", systemImage: "pencil") { renaming = session }
                                .accessibilityIdentifier("terminal-rename")
                        }
                        if let session = resumable(sessionID) {
                            // A terminal that ended while the agent runs again needs Attach, not another restart.
                            if session.state.isLive && !terminalEnded(sessionID) {
                                Button("Restart Conversation…", systemImage: "arrow.clockwise") {
                                    confirmingRestart = session
                                }
                                .accessibilityIdentifier("terminal-restart")
                            } else if !session.state.isLive {
                                Button("Resume Conversation", systemImage: "play") {
                                    resume(sessionID, restart: false)
                                }
                                .accessibilityIdentifier("terminal-resume")
                            }
                        }
                        Button("Close", systemImage: "xmark.rectangle") {
                            close(sessionID)
                        }
                    }
                }
            }
        }
        .task(id: model.selectedTab) {
            await model.attachSelectedTerminalIfNeeded()
        }
        .task(id: PluginLoadKey(sessionID: model.selectedTab, connected: model.isConnected)) {
            guard let sessionID = model.selectedTab, model.isConnected else { return }
            await model.loadPluginViews(for: sessionID)
        }
        .userActivity(SessionHandoff.activityType() ?? "", element: handoff) { handoff, activity in
            activity.title = handoff.title
            activity.isEligibleForHandoff = true
            activity.addUserInfoEntries(from: handoff.userInfo(scheme: MobileAppModel.urlScheme))
        }
        .confirmationDialog(
            "Restart “\(confirmingRestart?.title ?? "")”?",
            isPresented: Binding(get: { confirmingRestart != nil }, set: { if !$0 { confirmingRestart = nil } }),
            titleVisibility: .visible,
            presenting: confirmingRestart
        ) { session in
            Button("Restart") { resume(session.id, restart: true) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The agent quits and resumes the same conversation, picking up updated tools and settings. A turn in progress is interrupted.")
        }
        .renameSessionAlert(model: model, session: $renaming)
        .alert("Couldn't resume", isPresented: Binding(get: { resumeFailure != nil }, set: { if !$0 { resumeFailure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(resumeFailure ?? "")
        }
    }

    /// The open session, offered to a nearby Mac through Handoff while this screen shows it.
    private var handoff: SessionHandoff? {
        // Only while the terminal is on screen: not under a pushed Documents screen or in the background.
        guard scenePhase == .active, model.path.last == .terminal, SessionHandoff.activityType() != nil,
              let id = model.selectedTab, let session = model.session(id) else { return nil }
        return SessionHandoff(link: SessionLink(projectID: session.projectID, sessionID: session.id), title: session.title, hostName: model.hostName)
    }

    /// The session when the Mac can resume or restart its conversation from here.
    private func resumable(_ sessionID: UUID) -> SessionSummary? {
        guard model.sessionResumeIsSupported, let session = model.session(sessionID), session.resumable == true else { return nil }
        return session
    }

    private func terminalEnded(_ sessionID: UUID) -> Bool {
        if case .ended = model.terminals[sessionID]?.state { return true }
        return false
    }

    private func resume(_ sessionID: UUID, restart: Bool) {
        Task {
            do { try await model.resumeSession(sessionID, restart: restart) }
            catch { resumeFailure = (error as? RemoteClientError)?.userMessage ?? error.localizedDescription }
        }
    }

    /// How far the keyboard reaches above the bottom safe area, which the screen already keeps clear.
    private func updateKeyboardOverlap(_ note: Notification, hidden: Bool = false) {
        var overlap: CGFloat = 0
        if !hidden,
           let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
           let window = Self.keyWindow {
            let keyboard = window.convert(frame, from: window.screen.coordinateSpace)
            overlap = max(0, window.bounds.maxY - keyboard.minY - window.safeAreaInsets.bottom)
        }
        guard overlap != keyboardOverlap else { return }
        let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
        withAnimation(.easeOut(duration: duration)) {
            keyboardOverlap = overlap
        }
    }

    private static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
    }

    private func takeControl() {
        guard let sessionID = model.selectedTab else { return }
        Task { await model.takeControl(of: sessionID) }
    }

    @ViewBuilder
    private func banner(for sessionID: UUID, controller: RemoteSessionController?) -> some View {
        if model.resumingSessions.contains(sessionID) {
            HStack(spacing: 8) {
                ProgressView()
                Text("Resuming the conversation…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        } else if !model.isConnected {
            StatusBanner(
                title: "Disconnected · Last screen, not live",
                message: connectionMessage,
                actionTitle: model.isConnecting ? "Reconnecting…" : "Reconnect to same session",
                actionDisabled: model.isConnecting
            ) {
                Task { await model.retryTerminal(sessionID) }
            }
        } else if let controller {
            switch controller.state {
            case .controlLost(let message):
                StatusBanner(
                    title: "Terminal is in use on another device",
                    message: "\(message) Input is disabled here until you take control.",
                    actionTitle: "Take control"
                ) {
                    takeControl()
                }
            case .disconnected(let message):
                StatusBanner(
                    title: "Terminal detached",
                    message: "\(message) The session can continue on your Mac.",
                    actionTitle: "Reconnect"
                ) {
                    Task { await model.retryTerminal(sessionID) }
                }
            case .ended:
                if model.session(sessionID)?.state.isLive == true {
                    StatusBanner(
                        title: "Session running again",
                        message: "This session was resumed. Attach to its new terminal.",
                        actionTitle: "Attach"
                    ) {
                        Task { await model.reattachIfResumed(sessionID) }
                    }
                } else if resumable(sessionID)?.state.isLive == false {
                    StatusBanner(
                        title: "Session ended",
                        message: "The process exited on your Mac. Resume its conversation, or close it.",
                        actionTitle: "Resume conversation"
                    ) {
                        resume(sessionID, restart: false)
                    }
                } else {
                    StatusBanner(
                        title: "Session ended",
                        message: "The process exited on your Mac. Close it or launch a new session.",
                        actionTitle: "Close"
                    ) {
                        close(sessionID)
                    }
                }
            case .idle:
                StatusBanner(
                    title: "Not attached",
                    message: "This screen is not showing the live terminal yet.",
                    actionTitle: "Attach"
                ) {
                    Task { await model.retryTerminal(sessionID) }
                }
            case .attaching:
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Attaching…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            case .idle, .attached:
                EmptyView()
            }
        }
    }

    private var connectionMessage: String {
        if case .unavailable(let message) = model.connectionState {
            return "\(message) Input is disabled."
        }
        return "Mac unreachable. Input is disabled. The session can continue on your Mac. Check Wi-Fi and that the Mac is awake."
    }

    private func isInputEnabled(_ controller: RemoteSessionController?) -> Bool {
        guard model.isConnected, let controller else { return false }
        if case .attached = controller.state { return true }
        return false
    }

    private var projectName: String {
        guard let session = model.selectedSession, let inventory = model.inventory else { return "Terminal" }
        return inventory.project(session.projectID)?.name ?? "Terminal"
    }

    private var subtitle: String {
        guard let session = model.selectedSession else { return "No session open" }
        let control: String
        switch model.selectedTab.flatMap({ model.terminals[$0] })?.state {
        case .attached: control = "Controlled here"
        case .controlLost: control = "Controlled elsewhere"
        case .attaching: control = "Attaching"
        case .disconnected: control = "Detached"
        case .ended: control = "Ended"
        case .idle, .none: control = model.isConnected ? "Not attached" : "Disconnected"
        }
        let branch = session.branch ?? URL(fileURLWithPath: session.checkoutPath).lastPathComponent
        return "\(branch) · \(control)"
    }

    /// Detaches the session and returns to the list, rather than switching to another open session.
    private func close(_ sessionID: UUID) {
        model.closeTab(sessionID)
        model.path = [.sessions]
    }
}

/// Hosts the engine's view without the app knowing which engine is behind it. The engine view
/// fills the container, so every bounds change (rotation, keyboard, key bar) reaches the engine.
struct TerminalSurface: UIViewRepresentable {
    let adapter: any TerminalEngineAdapter

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .black
        let engineView = adapter.makeView()
        engineView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(engineView)
        NSLayoutConstraint.activate([
            engineView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            engineView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            engineView.topAnchor.constraint(equalTo: container.topAnchor),
            engineView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 320, height: proposal.height ?? 240)
    }
}

/// The fake engine renders nothing; show what it was fed so the flow is legible without SwiftTerm.
private struct FakeTerminalScreen: View {
    let text: String

    var body: some View {
        Text(text.isEmpty ? "Fake terminal engine — no output yet." : text)
            .font(.system(.footnote, design: .monospaced))
            .foregroundStyle(.green)
            .padding(12)
            .allowsHitTesting(false)
    }
}

/// Keys the software keyboard lacks. Encodings come from the adapter, never hard-coded here.
/// Ctrl is a one-shot modifier: tap it, then type any key on the keyboard (Ctrl+/ included) or pick a
/// shortcut from the row it reveals.
/// Shift and Option apply to the next arrow and can be combined.
/// The paperclip sends a photo or file to the Mac and pastes its path, when the Mac supports it.
struct KeyAccessoryBar: View {
    static let controlLetters: [Character] = ["c", "d", "z", "l", "r", "a", "e", "u", "k"]

    let adapter: any TerminalEngineAdapter
    var model: MobileAppModel?
    @State private var arrowModifiers: TerminalArrowModifiers = []
    @State private var controlArmed = false
    /// The adapter holding the armed Ctrl, so switching tabs disarms the one that was armed.
    @State private var armedAdapter: (any TerminalEngineAdapter)?
    @State private var keyboardVisible = false

    var body: some View {
        VStack(spacing: 0) {
            if controlArmed {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        Text("Ctrl +")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ForEach(Self.controlLetters, id: \.self) { letter in
                            key(String(letter).uppercased(), label: "Control \(letter)") {
                                adapter.sendKey(.control(letter))
                                setControlArmed(false)
                            }
                            .accessibilityIdentifier("key-ctrl-\(letter)")
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
                .scrollIndicators(.hidden)
                Divider()
            }
            HStack(spacing: 0) {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    key("Esc") { adapter.sendKey(.escape) }
                        .accessibilityIdentifier("key-esc")
                    key("Tab") { adapter.sendKey(.tab) }
                        .accessibilityIdentifier("key-tab")
                    Button {
                        setControlArmed(!controlArmed)
                    } label: {
                        Text("Ctrl")
                            .font(.system(.subheadline, design: .monospaced))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    .tint(controlArmed ? .accentColor : nil)
                    .accessibilityLabel(controlArmed ? "Control, armed" : "Control")
                    .accessibilityIdentifier("key-ctrl")
                    arrowModifier("Shift", label: "Shift", modifier: .shift)
                        .accessibilityIdentifier("key-shift")
                    arrowModifier("Opt", label: "Option", modifier: .option)
                        .accessibilityIdentifier("key-option")
                    key("←", label: "Left") { sendArrow(.left) }
                        .accessibilityIdentifier("key-left")
                    key("↑", label: "Up") { sendArrow(.up) }
                        .accessibilityIdentifier("key-up")
                    key("↓", label: "Down") { sendArrow(.down) }
                        .accessibilityIdentifier("key-down")
                    key("→", label: "Right") { sendArrow(.right) }
                        .accessibilityIdentifier("key-right")
                    key("Paste") {
                        if let text = UIPasteboard.general.string {
                            adapter.paste(text)
                        }
                    }
                    .accessibilityIdentifier("key-paste")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .scrollIndicators(.hidden)
            if let model, model.fileUploadIsSupported {
                FileUploadButton(model: model, adapter: adapter)
                    .padding(.horizontal, 8)
            }
            Divider().frame(height: 24)
            // Pinned outside the scrolling row so it is always reachable. Hiding the keyboard gives the
            // terminal the full screen; a tap on the terminal or this button brings it back.
            Button {
                if keyboardVisible {
                    adapter.makeView().endEditing(true)
                } else {
                    adapter.focus()
                }
            } label: {
                Image(systemName: keyboardVisible ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(.subheadline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(keyboardVisible ? "Hide keyboard" : "Show keyboard")
            .accessibilityIdentifier("key-keyboard")
            }
        }
        .background(Color(uiColor: .secondarySystemBackground))
        .onDisappear { setControlArmed(false) }
        .onChange(of: ObjectIdentifier(adapter)) { _, _ in setControlArmed(false) }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboardVisible = true }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardVisible = false }
    }

    /// While armed, the adapter applies Ctrl to the next typed key and reports back so the bar disarms.
    private func setControlArmed(_ armed: Bool) {
        controlArmed = armed
        armedAdapter?.disarmControl()
        armedAdapter = armed ? adapter : nil
        armedAdapter?.armControl {
            controlArmed = false
            armedAdapter = nil
        }
    }

    private func arrowModifier(_ title: String, label: String, modifier: TerminalArrowModifiers) -> some View {
        let armed = arrowModifiers.contains(modifier)
        return key(title, label: armed ? "\(label), armed for next arrow" : label) {
            if armed {
                arrowModifiers.remove(modifier)
            } else {
                arrowModifiers.insert(modifier)
            }
        }
        .tint(armed ? .accentColor : nil)
        .accessibilityAddTraits(armed ? .isSelected : [])
        .accessibilityHint("Applies to the next arrow button. Tap again to cancel.")
    }

    private func sendArrow(_ direction: TerminalArrowDirection) {
        adapter.sendKey(.arrow(direction, modifiers: arrowModifiers))
        arrowModifiers = []
    }

    private func key(_ title: String, label: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(.subheadline, design: .monospaced))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(label ?? title)
    }
}

private struct StatusBanner: View {
    let title: String
    let message: String
    let actionTitle: String
    var actionDisabled = false
    var action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline.weight(.semibold))
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
            Button(actionTitle, action: action)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(actionDisabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.yellow.opacity(0.15))
        .accessibilityIdentifier("terminal-banner")
    }
}

#Preview("Connected") {
    NavigationStack {
        SessionTerminalView(model: .preview())
    }
}

#Preview("Disconnected") {
    NavigationStack {
        SessionTerminalView(model: .preview(connected: false))
    }
}

/// Reloads the session's plugin views when another session opens or the connection comes back.
private struct PluginLoadKey: Equatable {
    var sessionID: UUID?
    var connected: Bool
}
