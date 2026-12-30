import Foundation
import Testing
@testable import ChauffeurRemoteProtocol

struct EnvelopeTests {

    // MARK: - Fixtures

    private static let sessionSummary = SessionSummary(
        id: UUID(),
        projectID: UUID(),
        folderID: UUID(),
        title: "Fix crash",
        kind: .codex,
        state: .running,
        checkoutPath: "/tmp/checkout",
        createdAt: Date(timeIntervalSince1970: 1_000),
        updatedAt: Date(timeIntervalSince1970: 2_000)
    )

    private static let operationStatus = OperationStatus(
        operationKey: UUID(),
        phase: .launching,
        updatedAt: Date(timeIntervalSince1970: 3_000)
    )

    private static let launchSpec = LaunchSpec(projectID: UUID(), folderID: UUID())

    private static func remoteOperationCases() -> [RemoteOperation] {
        [
            .hello(HelloRequest(deviceID: UUID(), deviceToken: "tok", clientName: "iPhone", clientVersion: "1.0", protocolVersion: 1)),
            .pair(PairRequest(deviceName: "iPhone", protocolVersion: 1)),
            .listInventory(ListInventoryRequest(sinceRevision: 5)),
            .listWorktreeBranches(ListWorktreeBranchesRequest(projectID: UUID(), folderID: UUID())),
            .previewWorktreeDestination(PreviewWorktreeRequest(projectID: UUID(), folderID: UUID(), branch: "feature/x")),
            .launch(LaunchOperationRequest(operationKey: UUID(), fingerprint: "abc", launch: launchSpec)),
            .getOperationStatus(OperationStatusRequest(operationKey: UUID())),
            .attachTerminal(AttachTerminalRequest(sessionID: UUID(), cols: 80, rows: 24)),
            .terminalResize(TerminalResizeRequest(generation: 1, cols: 80, rows: 24)),
            .detachTerminal(DetachTerminalRequest(generation: 1)),
            .getKeepAwake,
            .setKeepAwakeSettings(KeepAwakeSettings(automatic: true, waitingMinutes: 45)),
            .setKeepAwakeTimer(KeepAwakeTimerRequest(until: Date(timeIntervalSince1970: 9_000))),
            .resolveTicket(ResolveTicketRequest(projectID: UUID(), folderID: UUID(), text: "https://acme.atlassian.net/browse/MBL-1")),
            .createGroup(CreateGroupRequest(projectID: UUID(), name: "Review")),
            .stopSession(StopSessionRequest(sessionID: UUID(), force: true)),
            .resumeSession(ResumeSessionRequest(sessionID: UUID(), restart: true)),
            .renameSession(RenameSessionRequest(sessionID: UUID(), title: "Review fixes")),
            .getSuspendPlan(SuspendPlanRequest(projectID: UUID())),
            .suspendProject(SuspendProjectRequest(projectID: UUID(), interruptBusy: true)),
            .restoreProject(RestoreProjectRequest(projectID: UUID(), sessionIDs: [UUID()], shownSessionIDs: [UUID(), UUID()])),
            .answerWorktreeRemoval(AnswerWorktreeRemovalRequest(requestID: UUID(), approve: true)),
            .listSessionPlugins(SessionPluginsRequest(sessionID: UUID())),
            .fetchPluginImage(PluginImageRequest(sessionID: UUID(), pluginID: "ps5", viewID: "screen")),
            .setNetworkSharing(NetworkSharingState(enabled: true, scope: .anyAddress)),
            .answerDeviceRequest(DeviceHTTPAnswer(requestID: UUID(), response: DeviceHTTPResponse(status: 200, url: "http://10.0.0.2/", headers: [HTTPHeaderField(name: "Content-Type", value: "text/plain")], body: Data("ok".utf8), truncated: true))),
            .answerDeviceRequest(DeviceHTTPAnswer(requestID: UUID(), error: RemoteError(code: "blocked_by_scope", message: "Not private"))),
            .readWorktreeChanges(WorktreeChangesRequest(projectID: UUID(), folderID: UUID(), path: "/repo", query: .history(olderLimit: 50), knownVersion: "v1")),
            .readWorktreeChanges(WorktreeChangesRequest(projectID: UUID(), folderID: UUID(), path: "/repo", query: .changeset(.commit(sha: "abcd", repository: "libs/core")))),
            .readWorktreeChanges(WorktreeChangesRequest(projectID: UUID(), folderID: UUID(), path: "/repo", query: .patch(ChangedFile(path: "a.txt", status: .renamed))))
        ]
    }

    private static func remoteResultCases() -> [RemoteResult] {
        [
            .hostInfo(HostInfo(hostID: UUID(), hostName: "Mac", runtimeVersion: "1.0", build: "100", protocolVersion: 1)),
            .pairing(PairingResult(remoteAccessKey: Data([1, 2, 3]), deviceID: UUID(), deviceToken: "tok", mainPort: 4000, hostID: UUID(), hostName: "Mac")),
            .inventory(InventorySnapshot(revision: 1, hostName: "Mac", generatedAt: Date(timeIntervalSince1970: 4_000))),
            .worktreeBranches([WorktreeBranchOption(name: "main", checkoutPath: "/repo", isCheckedOut: true)]),
            .worktreeDestination(WorktreeDestinationPreview(path: "/tmp/wt")),
            .operation(operationStatus),
            .attachment(AttachmentInfo(generation: 1, sessionID: UUID(), cols: 80, rows: 24)),
            .keepAwake(KeepAwakeStatus(settings: KeepAwakeSettings(automatic: true, waitingMinutes: 45), manualUntil: Date(timeIntervalSince1970: 9_000), qualifyingAgents: 2, assertionHeld: true)),
            .ticketSuggestion(TicketSuggestionResult(ticket: TicketSuggestion(key: "MBL-1", number: "1", url: "https://acme.atlassian.net/browse/MBL-1", branch: "feat/mbl-1", title: "MBL-1", task: nil))),
            .ticketSuggestion(TicketSuggestionResult(ticket: nil)),
            .group(GroupSummary(id: UUID(), name: "Review")),
            .suspendPlan(RemoteSuspendPlan(
                projectID: UUID(),
                agents: [.init(sessionID: UUID(), title: "Agent", kind: .claude, conversationRecorded: false, activity: .working)],
                shells: [.init(sessionID: UUID(), title: "Shell")],
                blockers: [.init(sessionID: UUID(), title: "Kimi", reason: "Close it first.")]
            )),
            .restoreResult(RemoteRestoreResult(restored: [UUID()], failures: [.init(sessionID: UUID(), title: "Agent", message: "Missing checkout")])),
            .sessionPlugins(SessionPluginList(sessionID: UUID(), views: [PluginViewSummary(pluginID: "ps5", viewID: "screen", pluginTitle: "PS5", title: "PS5 Screen", kind: "image", refreshSeconds: 3)])),
            .pluginImage(PluginImage(pluginID: "ps5", viewID: "screen", contentType: "image/jpeg", fetchedAt: Date(timeIntervalSince1970: 5_000), data: Data([0xFF, 0xD8]))),
            .worktreeChanges(WorktreeChangesReply(version: "v1", content: .patch(FilePatch(text: "@@ -1 +1 @@", truncated: true)))),
            .worktreeChanges(WorktreeChangesReply(version: "v1", content: nil)),
            .ack
        ]
    }

    private static func remoteEventCases() -> [RemoteEvent] {
        [
            .inventoryChanged(revision: 9),
            .sessionChanged(sessionSummary),
            .attachmentEnded(generation: 2, reason: .slowConsumer, message: "too slow"),
            .attachmentEnded(generation: 2, reason: .revoked, message: nil),
            .operationUpdated(operationStatus),
            .accessRevoked,
            .deviceHTTPRequest(DeviceHTTPRequest(sessionID: UUID(), sessionTitle: "Agent", method: "POST", url: "http://192.168.1.1/api", headers: [HTTPHeaderField(name: "X-Key", value: "1")],
                                                 body: Data("{}".utf8), timeoutSeconds: 20, allowInsecureTLS: true))
        ]
    }

    // MARK: - Round trips

    @Test(arguments: remoteOperationCases())
    func remoteOperationRoundTrips(operation: RemoteOperation) throws {
        let data = try RemoteJSON.encode(operation)
        let decoded = try RemoteJSON.decode(RemoteOperation.self, from: data)
        #expect(decoded == operation)
    }

    @Test(arguments: remoteResultCases())
    func remoteResultRoundTrips(result: RemoteResult) throws {
        let data = try RemoteJSON.encode(result)
        let decoded = try RemoteJSON.decode(RemoteResult.self, from: data)
        #expect(decoded == result)
    }

    @Test(arguments: remoteEventCases())
    func remoteEventRoundTrips(event: RemoteEvent) throws {
        let data = try RemoteJSON.encode(event)
        let decoded = try RemoteJSON.decode(RemoteEvent.self, from: data)
        #expect(decoded == event)
    }

    // MARK: - Wire "kind" strings

    private static func kindString(from data: Data) throws -> String {
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try #require(object["kind"] as? String)
    }

    @Test(arguments: zip(
        remoteOperationCases(),
        [
            "hello", "pair", "listInventory", "listWorktreeBranches", "previewWorktreeDestination", "launch",
            "getOperationStatus", "attachTerminal", "terminalResize", "detachTerminal", "getKeepAwake",
            "setKeepAwakeSettings", "setKeepAwakeTimer", "resolveTicket", "createGroup", "stopSession",
            "resumeSession", "renameSession", "getSuspendPlan", "suspendProject", "restoreProject", "answerWorktreeRemoval",
            "listSessionPlugins", "fetchPluginImage", "setNetworkSharing", "answerDeviceRequest", "answerDeviceRequest",
            "readWorktreeChanges", "readWorktreeChanges", "readWorktreeChanges"
        ]
    ))
    func remoteOperationKindStrings(operation: RemoteOperation, expectedKind: String) throws {
        let data = try RemoteJSON.encode(operation)
        #expect(try Self.kindString(from: data) == expectedKind)
        #expect(operation.kind == expectedKind)
    }

    @Test(arguments: zip(
        remoteResultCases(),
        ["hostInfo", "pairing", "inventory", "worktreeBranches", "worktreeDestination", "operation", "attachment", "keepAwake", "ticketSuggestion", "ticketSuggestion", "group",
         "suspendPlan", "restoreResult", "sessionPlugins", "pluginImage", "worktreeChanges", "worktreeChanges", "ack"]
    ))
    func remoteResultKindStrings(result: RemoteResult, expectedKind: String) throws {
        let data = try RemoteJSON.encode(result)
        #expect(try Self.kindString(from: data) == expectedKind)
        #expect(result.kind == expectedKind)
    }

    @Test(arguments: zip(
        remoteEventCases(),
        ["inventoryChanged", "sessionChanged", "attachmentEnded", "attachmentEnded", "operationUpdated", "accessRevoked", "deviceHTTPRequest"]
    ))
    func remoteEventKindStrings(event: RemoteEvent, expectedKind: String) throws {
        let data = try RemoteJSON.encode(event)
        #expect(try Self.kindString(from: data) == expectedKind)
    }

    // MARK: - Unknown kind

    @Test func unknownOperationKindFailsToDecode() {
        let json = Data(#"{"kind":"doesNotExist","payload":{}}"#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try RemoteJSON.decode(RemoteOperation.self, from: json)
        }
    }

    @Test func unknownResultKindFailsToDecode() {
        let json = Data(#"{"kind":"doesNotExist","payload":{}}"#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try RemoteJSON.decode(RemoteResult.self, from: json)
        }
    }

    @Test func unknownEventKindFailsToDecode() {
        let json = Data(#"{"kind":"doesNotExist","payload":{}}"#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try RemoteJSON.decode(RemoteEvent.self, from: json)
        }
    }

    // MARK: - RemoteRequest / RemoteResponse / RemoteError

    @Test func hostsAdvertiseProjectSuspension() {
        #expect(RemoteProtocol.capabilities.contains(RemoteProtocol.projectSuspension))
    }

    /// Older Macs send neither field; a future activity this build doesn't know reads as possibly working.
    @Test func suspensionFieldsDecodeFromOlderAndNewerHosts() throws {
        let session = SessionSummary(id: UUID(), projectID: UUID(), folderID: UUID(), title: "Agent", kind: .claude, state: .exited,
                                     checkoutPath: "/repo", createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1))
        var object = try #require(try JSONSerialization.jsonObject(with: RemoteJSON.encode(session)) as? [String: Any])
        #expect(object["suspendedAt"] == nil)
        object.removeValue(forKey: "restoreError")
        let decoded = try RemoteJSON.decode(SessionSummary.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.suspendedAt == nil && decoded.restoreError == nil)

        let agent = #"{"sessionID":"\#(UUID().uuidString)","title":"A","kind":"claude","conversationRecorded":true,"activity":"paused"}"#
        #expect(try RemoteJSON.decode(RemoteSuspendPlan.Agent.self, from: Data(agent.utf8)).activity == .unknown)
    }

    @Test func remoteRequestDefaultProtocolVersionIsOne() {
        let request = RemoteRequest(operation: .pair(PairRequest(deviceName: "iPhone", protocolVersion: 1)))
        #expect(request.protocolVersion == 1)
    }

    @Test func remoteErrorConformsToErrorAndRoundTrips() throws {
        let error = RemoteError(code: "not_found", message: "Session missing", retryable: true)
        let data = try RemoteJSON.encode(error)
        let decoded = try RemoteJSON.decode(RemoteError.self, from: data)
        #expect(decoded == error)

        let thrown: any Error = error
        #expect((thrown as? RemoteError) == error)
    }

    @Test func remoteResponseRoundTripsWithResultOrError() throws {
        let resultResponse = RemoteResponse(id: UUID(), result: .ack)
        let resultData = try RemoteJSON.encode(resultResponse)
        let decodedResult = try RemoteJSON.decode(RemoteResponse.self, from: resultData)
        #expect(decodedResult == resultResponse)

        let errorResponse = RemoteResponse(id: UUID(), error: RemoteError(code: "boom", message: "bad"))
        let errorData = try RemoteJSON.encode(errorResponse)
        let decodedError = try RemoteJSON.decode(RemoteResponse.self, from: errorData)
        #expect(decodedError == errorResponse)
    }

    // MARK: - Fingerprint

    @Test func computeFingerprintIsStableForIdenticalInputs() {
        let worktree = WorktreeCreationSpec(branch: "feature/x", baseRef: "main")
        let launch = LaunchSpec(projectID: UUID(), folderID: UUID())

        let first = LaunchOperationRequest.computeFingerprint(newWorktree: worktree, launch: launch)
        let second = LaunchOperationRequest.computeFingerprint(newWorktree: worktree, launch: launch)
        #expect(first == second)
    }

    @Test func launchWithoutCoordinationEncodesAsBeforeTheFieldExisted() throws {
        let plain = LaunchSpec(projectID: UUID(), folderID: UUID())
        let plainJSON = try #require(String(data: RemoteJSON.encode(plain), encoding: .utf8))
        #expect(!plainJSON.contains("coordinationEnabled"))

        var coordinated = plain
        coordinated.coordinationEnabled = true
        #expect(try RemoteJSON.decode(LaunchSpec.self, from: RemoteJSON.encode(coordinated)).coordinationEnabled == true)
        #expect(LaunchOperationRequest.computeFingerprint(newWorktree: nil, launch: plain) != LaunchOperationRequest.computeFingerprint(newWorktree: nil, launch: coordinated))
    }

    @Test func computeFingerprintDiffersWhenBranchChanges() {
        let launch = LaunchSpec(projectID: UUID(), folderID: UUID())
        let worktreeA = WorktreeCreationSpec(branch: "feature/a", baseRef: "main")
        let worktreeB = WorktreeCreationSpec(branch: "feature/b", baseRef: "main")

        let fingerprintA = LaunchOperationRequest.computeFingerprint(newWorktree: worktreeA, launch: launch)
        let fingerprintB = LaunchOperationRequest.computeFingerprint(newWorktree: worktreeB, launch: launch)
        #expect(fingerprintA != fingerprintB)
    }
}
