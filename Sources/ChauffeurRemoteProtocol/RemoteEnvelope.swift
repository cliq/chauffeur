import Foundation

public enum RemoteProtocol {
    public static let version = 1
    /// The runtime's main port in Release and Debug builds; pairing listens on the next port.
    public static let releasePort = 51847
    public static let debugPort = 51848
    public static let capabilities = ["terminal.binary.v1", "launch.worktree.v1", "inventory.v1", "progress.v1", "worktree.branches.v1", openSessionKinds, keepAwake, fileUpload, ticketResolution, launchCoordination, groupCreation, sessionStop, sessionResume, sessionRename, documents, documentChunks, projectSuspension, worktreeRemovalPrompt, worktreeRemovalByOthers, plugins, deviceHTTP, worktreeChanges]
    /// A client with this capability decodes any session kind (an unknown one as `agent`). Builds without it fail to
    /// decode a whole inventory that names a kind they don't know, so the Mac sends them `shell` instead.
    public static let openSessionKinds = "sessionKinds.open.v1"
    public static let keepAwake = "keepAwake.v1"
    /// The Mac accepts `uploadFileChunk` and keeps finished files in a temporary folder.
    public static let fileUpload = "upload.v1"
    /// The Mac answers `resolveTicket` with the repository's branch template applied.
    public static let ticketResolution = "ticket.resolve.v1"
    /// The Mac honors `LaunchSpec.coordinationEnabled`; older Macs launch every remote agent without it.
    public static let launchCoordination = "launch.coordination.v1"
    /// The Mac accepts `createGroup`.
    public static let groupCreation = "group.create.v1"
    /// The Mac accepts `stopSession`.
    public static let sessionStop = "session.stop.v1"
    /// The Mac accepts `resumeSession` and reports `SessionSummary.resumable`.
    public static let sessionResume = "session.resume.v1"
    /// The Mac accepts `renameSession`.
    public static let sessionRename = "session.rename.v1"
    /// The Mac accepts `listSessionDocuments` and `readDocument`.
    public static let documents = "documents.v1"
    /// The Mac accepts `readDocumentChunk`, which sends binary files such as images in pieces.
    public static let documentChunks = "documents.chunks.v1"
    /// The Mac accepts `getSuspendPlan`, `suspendProject` and `restoreProject`, and reports `SessionSummary.suspendedAt`.
    public static let projectSuspension = "project.suspend.v1"
    /// Host: the inventory lists `worktreeRemovalRequests` and the Mac accepts `answerWorktreeRemoval`.
    /// Client: it asks the user about them, so an agent removing the worktree of a session the client
    /// shows waits for an answer instead of ending at once.
    public static let worktreeRemovalPrompt = "worktree.removal.confirm.v1"
    /// Host: `worktreeRemovalRequests` include an agent asking to remove a worktree other sessions use, with
    /// `requesterTitle` set. Client: it words those prompts as such; builds without it are never sent them.
    public static let worktreeRemovalByOthers = "worktree.removal.others.v1"
    /// The Mac accepts `listSessionPlugins` and `fetchPluginImage`.
    public static let plugins = "plugins.v1"
    /// Host: it accepts `setNetworkSharing` and `answerDeviceRequest`. Client: it answers `deviceHTTPRequest`
    /// events by making the request on its own network, within the user's sharing setting.
    public static let deviceHTTP = "device.http.v1"
    /// The Mac accepts `readWorktreeChanges`.
    public static let worktreeChanges = "worktree.changes.v1"
    /// The kinds every client decodes, including those without `openSessionKinds`.
    public static let legacySessionKinds: Set<RemoteSessionKind> = [.codex, .claude, .shell]
}

public struct RemoteError: Codable, Equatable, Sendable, Error {
    public var code: String
    public var message: String
    public var retryable: Bool

    public init(code: String, message: String, retryable: Bool = false) {
        self.code = code
        self.message = message
        self.retryable = retryable
    }
}

public struct RemoteRequest: Codable, Equatable, Sendable {
    public var protocolVersion: Int
    public var id: UUID
    public var operation: RemoteOperation

    public init(id: UUID = UUID(), operation: RemoteOperation) {
        self.protocolVersion = RemoteProtocol.version
        self.id = id
        self.operation = operation
    }
}

public struct RemoteResponse: Codable, Equatable, Sendable {
    public var id: UUID
    public var result: RemoteResult?
    public var error: RemoteError?

    public init(id: UUID, result: RemoteResult) {
        self.id = id
        self.result = result
        self.error = nil
    }

    public init(id: UUID, error: RemoteError) {
        self.id = id
        self.result = nil
        self.error = error
    }
}

/// Out-of-band notifications pushed from the Mac runtime to attached clients.
public enum RemoteEvent: Equatable, Sendable, Codable {
    case inventoryChanged(revision: UInt64)
    case sessionChanged(SessionSummary)
    case attachmentEnded(generation: UInt64, reason: AttachmentEndReason, message: String?)
    case operationUpdated(OperationStatus)
    case accessRevoked
    /// Only sent to a client that listed `RemoteProtocol.deviceHTTP`: older builds reject unknown kinds.
    case deviceHTTPRequest(DeviceHTTPRequest)

    private struct InventoryChangedPayload: Codable {
        var revision: UInt64
    }

    private struct AttachmentEndedPayload: Codable {
        var generation: UInt64
        var reason: AttachmentEndReason
        var message: String?
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: RemoteEnvelopeCodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "inventoryChanged":
            let payload = try container.decode(InventoryChangedPayload.self, forKey: .payload)
            self = .inventoryChanged(revision: payload.revision)
        case "sessionChanged":
            self = .sessionChanged(try container.decode(SessionSummary.self, forKey: .payload))
        case "attachmentEnded":
            let payload = try container.decode(AttachmentEndedPayload.self, forKey: .payload)
            self = .attachmentEnded(generation: payload.generation, reason: payload.reason, message: payload.message)
        case "operationUpdated":
            self = .operationUpdated(try container.decode(OperationStatus.self, forKey: .payload))
        case "accessRevoked":
            self = .accessRevoked
        case "deviceHTTPRequest":
            self = .deviceHTTPRequest(try container.decode(DeviceHTTPRequest.self, forKey: .payload))
        default:
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Unknown RemoteEvent kind: \(kind)"
                )
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: RemoteEnvelopeCodingKeys.self)
        switch self {
        case .inventoryChanged(let revision):
            try container.encode("inventoryChanged", forKey: .kind)
            try container.encode(InventoryChangedPayload(revision: revision), forKey: .payload)
        case .sessionChanged(let summary):
            try container.encode("sessionChanged", forKey: .kind)
            try container.encode(summary, forKey: .payload)
        case .attachmentEnded(let generation, let reason, let message):
            try container.encode("attachmentEnded", forKey: .kind)
            try container.encode(AttachmentEndedPayload(generation: generation, reason: reason, message: message), forKey: .payload)
        case .operationUpdated(let status):
            try container.encode("operationUpdated", forKey: .kind)
            try container.encode(status, forKey: .payload)
        case .accessRevoked:
            try container.encode("accessRevoked", forKey: .kind)
        case .deviceHTTPRequest(let request):
            try container.encode("deviceHTTPRequest", forKey: .kind)
            try container.encode(request, forKey: .payload)
        }
    }
}

/// Shared `kind` / `payload` discriminator coding keys for the hand-written
/// `Codable` conformances of `RemoteOperation`, `RemoteResult`, and `RemoteEvent`.
enum RemoteEnvelopeCodingKeys: String, CodingKey {
    case kind
    case payload
}
