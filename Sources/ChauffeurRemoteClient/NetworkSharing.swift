import Foundation
import ChauffeurRemoteProtocol

/// The user's choice to let agents on one Mac make HTTP requests through this phone.
public struct NetworkSharingSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var scope: NetworkSharingScope
    /// When sharing turns itself off; `nil` keeps it on until the user turns it off or the app quits.
    public var expiresAt: Date?

    public init(enabled: Bool = false, scope: NetworkSharingScope = .privateAddresses, expiresAt: Date? = nil) {
        self.enabled = enabled; self.scope = scope; self.expiresAt = expiresAt
    }

    public func isActive(at date: Date = Date()) -> Bool {
        enabled && (expiresAt.map { $0 > date } ?? true)
    }

    /// What the Mac is told.
    public func state(at date: Date = Date()) -> NetworkSharingState {
        NetworkSharingState(enabled: isActive(at: date), scope: scope)
    }
}

/// One agent request this phone handled, for the request log.
public struct NetworkRequestLogEntry: Identifiable, Equatable, Sendable {
    public var id: UUID
    public var date: Date
    public var sessionTitle: String?
    public var method: String
    public var url: String
    public var status: Int?
    public var error: String?
    public var duration: TimeInterval

    public init(id: UUID, date: Date, sessionTitle: String?, method: String, url: String, status: Int?, error: String?, duration: TimeInterval) {
        self.id = id; self.date = date; self.sessionTitle = sessionTitle; self.method = method
        self.url = url; self.status = status; self.error = error; self.duration = duration
    }
}
