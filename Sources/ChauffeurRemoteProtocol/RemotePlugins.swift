import Foundation

// MARK: - Plugin views

/// The view kinds this build of the phone can show. Plugin files on the Mac may name others; the phone
/// skips views whose kind it does not know, so `kind` stays a string on the wire.
public enum PluginViewKind {
    /// An image the Mac fetches from the view's URL each time the phone asks for it.
    public static let image = "image"
}

public struct SessionPluginsRequest: Codable, Equatable, Sendable {
    public var sessionID: UUID
    public init(sessionID: UUID) { self.sessionID = sessionID }
}

/// One view a plugin file on the Mac offers for a session. The Mac never sends the view's URL: the phone
/// names the view by `pluginID` and `viewID` and the Mac looks the URL up again.
public struct PluginViewSummary: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var pluginID: String
    public var viewID: String
    public var pluginTitle: String
    public var title: String
    public var kind: String
    /// The interval auto-refresh uses, at least one second; `nil` leaves the phone's default.
    public var refreshSeconds: Int?

    public var id: String { "\(pluginID)/\(viewID)" }

    public init(pluginID: String, viewID: String, pluginTitle: String, title: String, kind: String, refreshSeconds: Int? = nil) {
        self.pluginID = pluginID; self.viewID = viewID; self.pluginTitle = pluginTitle
        self.title = title; self.kind = kind; self.refreshSeconds = refreshSeconds
    }
}

public struct SessionPluginList: Codable, Equatable, Sendable {
    public var sessionID: UUID
    public var views: [PluginViewSummary]

    public init(sessionID: UUID, views: [PluginViewSummary]) {
        self.sessionID = sessionID; self.views = views
    }
}

public struct PluginImageRequest: Codable, Equatable, Sendable {
    public var sessionID: UUID
    public var pluginID: String
    public var viewID: String

    public init(sessionID: UUID, pluginID: String, viewID: String) {
        self.sessionID = sessionID; self.pluginID = pluginID; self.viewID = viewID
    }
}

public struct PluginImage: Codable, Equatable, Sendable {
    /// The largest image the Mac sends; base64 in the JSON envelope keeps it under the frame limit.
    public static let maxBytes = 2_621_440

    public var pluginID: String
    public var viewID: String
    public var contentType: String
    public var fetchedAt: Date
    public var data: Data

    public init(pluginID: String, viewID: String, contentType: String, fetchedAt: Date, data: Data) {
        self.pluginID = pluginID; self.viewID = viewID; self.contentType = contentType
        self.fetchedAt = fetchedAt; self.data = data
    }
}

// MARK: - Phone network bridge

/// Which addresses an agent may reach through the phone.
public enum NetworkSharingScope: String, Codable, Equatable, Sendable, CaseIterable {
    /// Private, link-local and `.local` addresses only.
    case privateAddresses
    case anyAddress
}

/// What the phone tells the Mac about its network sharing setting, so an agent's request fails at once
/// with the right reason. The phone enforces the setting itself on every request.
public struct NetworkSharingState: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var scope: NetworkSharingScope

    public init(enabled: Bool, scope: NetworkSharingScope) {
        self.enabled = enabled; self.scope = scope
    }
}

public struct HTTPHeaderField: Codable, Equatable, Hashable, Sendable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name; self.value = value
    }
}

/// An HTTP request an agent asked the phone to make on its own network.
public struct DeviceHTTPRequest: Codable, Equatable, Sendable, Identifiable {
    /// The largest request body the Mac forwards.
    public static let maxBodyBytes = 2_097_152
    public static let defaultTimeoutSeconds = 15
    public static let maxTimeoutSeconds = 60

    public var id: UUID
    /// The session whose agent asked, for the phone's request log.
    public var sessionID: UUID
    public var sessionTitle: String?
    public var method: String
    public var url: String
    public var headers: [HTTPHeaderField]
    public var body: Data?
    public var timeoutSeconds: Int
    /// Accept a certificate the system does not trust; the phone honours it only for private addresses.
    public var allowInsecureTLS: Bool

    public init(id: UUID = UUID(), sessionID: UUID, sessionTitle: String? = nil, method: String, url: String, headers: [HTTPHeaderField] = [],
                body: Data? = nil, timeoutSeconds: Int = DeviceHTTPRequest.defaultTimeoutSeconds, allowInsecureTLS: Bool = false) {
        self.id = id; self.sessionID = sessionID; self.sessionTitle = sessionTitle
        self.method = method; self.url = url; self.headers = headers; self.body = body
        self.timeoutSeconds = timeoutSeconds; self.allowInsecureTLS = allowInsecureTLS
    }
}

public struct DeviceHTTPResponse: Codable, Equatable, Sendable {
    /// The largest response body the phone sends back; the rest is dropped and `truncated` is set.
    public static let maxBodyBytes = 2_621_440

    public var status: Int
    /// The URL after redirects.
    public var url: String
    public var headers: [HTTPHeaderField]
    public var body: Data
    public var truncated: Bool

    public init(status: Int, url: String, headers: [HTTPHeaderField], body: Data, truncated: Bool = false) {
        self.status = status; self.url = url; self.headers = headers
        self.body = body; self.truncated = truncated
    }
}

/// The phone's answer to a `deviceHTTPRequest` event: the response, or why there is none.
public struct DeviceHTTPAnswer: Codable, Equatable, Sendable {
    public var requestID: UUID
    public var response: DeviceHTTPResponse?
    public var error: RemoteError?

    public init(requestID: UUID, response: DeviceHTTPResponse) {
        self.requestID = requestID; self.response = response; self.error = nil
    }

    public init(requestID: UUID, error: RemoteError) {
        self.requestID = requestID; self.response = nil; self.error = error
    }
}
