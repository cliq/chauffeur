import Foundation
import ChauffeurRemoteProtocol
import ChauffeurRemoteClient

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

    private static func networkSharingKey(_ hostID: UUID) -> String {
        "chauffeur.remote.networkSharing.\(hostID.uuidString)"
    }
}
