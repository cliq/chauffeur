import Foundation
import ChauffeurRemoteProtocol
import ChauffeurRemoteClient
import UIKit

/// How long network sharing stays on once the user turns it on.
enum NetworkSharingDuration: String, CaseIterable, Identifiable {
    case oneHour
    case fourHours
    case untilQuit

    var id: String { rawValue }

    var label: String {
        switch self {
        case .oneHour: "1 Hour"
        case .fourHours: "4 Hours"
        case .untilQuit: "Until the App Quits"
        }
    }

    func expiry(from date: Date = Date()) -> Date? {
        switch self {
        case .oneHour: date.addingTimeInterval(60 * 60)
        case .fourHours: date.addingTimeInterval(4 * 60 * 60)
        case .untilQuit: nil
        }
    }
}

extension MobileAppModel {
    // MARK: - Plugins

    var pluginsAreSupported: Bool {
        isConnected && session?.isPluginsSupported == true
    }

    /// Asks the Mac which plugin views the session has. Views of a kind this build cannot show are left out.
    func loadPluginViews(for sessionID: UUID) async {
        guard pluginsAreSupported, let session else { return }
        guard let list = try? await session.sessionPlugins(sessionID: sessionID) else { return }
        pluginViews[sessionID] = list.views.filter { $0.kind == PluginViewKind.image }
    }

    // MARK: - Network sharing

    var networkSharingIsSupported: Bool {
        isConnected && session?.isDeviceHTTPSupported == true
    }

    var networkSharing: NetworkSharingSettings {
        session?.networkSharing ?? NetworkSharingSettings()
    }

    var networkLog: [NetworkRequestLogEntry] {
        session?.networkLog ?? []
    }

    /// True when an agent in this session can make requests through the phone right now.
    func sharesNetwork(with sessionID: UUID) -> Bool {
        guard networkSharingIsSupported, networkSharing.isActive(), case .attached = terminals[sessionID]?.state else { return false }
        return true
    }

    func setNetworkSharing(_ settings: NetworkSharingSettings) {
        guard let session else { return }
        session.networkSharing = settings
        if let defaults, let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: Self.networkSharingKey(session.savedHost.hostID))
        }
        scheduleNetworkSharingExpiry()
    }

    /// Restores the setting for a Mac. Sharing that was on "until the app quits" or has expired comes back off.
    func restoreNetworkSharing(on session: RemoteHostSession) {
        guard let data = defaults?.data(forKey: Self.networkSharingKey(session.savedHost.hostID)),
              var settings = try? JSONDecoder().decode(NetworkSharingSettings.self, from: data) else { return }
        if settings.expiresAt == nil || !settings.isActive() {
            settings.enabled = false
            settings.expiresAt = nil
        }
        session.networkSharing = settings
        scheduleNetworkSharingExpiry()
    }

    private func scheduleNetworkSharingExpiry() {
        networkSharingExpiry?.cancel()
        guard let expiresAt = session?.networkSharing.expiresAt, session?.networkSharing.enabled == true else { return }
        networkSharingExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, expiresAt.timeIntervalSinceNow)))
            guard !Task.isCancelled, let self, var settings = self.session?.networkSharing, settings.expiresAt == expiresAt else { return }
            settings.enabled = false
            settings.expiresAt = nil
            self.setNetworkSharing(settings)
        }
    }

    // MARK: - Serving agents while away

    /// How long the screen stays awake after an agent's last request through the phone.
    static let screenAwakeAfterRequest: Duration = .seconds(180)
    /// Seconds of granted background time left when the terminal is detached, so the detach still reaches the Mac.
    static let backgroundGraceMargin: TimeInterval = 5

    /// Keeps auto-lock from suspending the app in the middle of an agent's run of requests.
    func noteDeviceRequest() {
        UIApplication.shared.isIdleTimerDisabled = true
        screenAwakeReset?.cancel()
        screenAwakeReset = Task { [weak self] in
            try? await Task.sleep(for: Self.screenAwakeAfterRequest)
            guard !Task.isCancelled else { return }
            UIApplication.shared.isIdleTimerDisabled = false
            self?.screenAwakeReset = nil
        }
    }

    /// Asks iOS for background time and detaches the visible terminal shortly before it runs out.
    /// Returns false when iOS grants none.
    func startBackgroundGrace() -> Bool {
        endBackgroundGrace(detach: false)
        let task = UIApplication.shared.beginBackgroundTask(withName: "Chauffeur network sharing") { [weak self] in
            MainActor.assumeIsolated { self?.endBackgroundGrace(detach: true) }
        }
        guard task != .invalid else { return false }
        let remaining = UIApplication.shared.backgroundTimeRemaining
        let wait = remaining.isFinite ? max(0, remaining - Self.backgroundGraceMargin) : 25
        let detach = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.endBackgroundGrace(detach: true)
        }
        backgroundGrace = (task, detach)
        return true
    }

    /// Ends the background time, first detaching the visible terminal when the app is still away.
    func endBackgroundGrace(detach: Bool) {
        guard let grace = backgroundGrace else { return }
        backgroundGrace = nil
        grace.detach.cancel()
        guard detach, let id = selectedTab, let controller = terminals[id] else {
            UIApplication.shared.endBackgroundTask(grace.task)
            return
        }
        Task {
            await controller.detach()
            UIApplication.shared.endBackgroundTask(grace.task)
        }
    }

    private static func networkSharingKey(_ hostID: UUID) -> String {
        "chauffeur.remote.networkSharing.\(hostID.uuidString)"
    }
}
