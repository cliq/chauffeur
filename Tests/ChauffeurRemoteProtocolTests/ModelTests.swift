import Foundation
import Testing
@testable import ChauffeurRemoteProtocol

struct ModelTests {
    @Test func unknownSessionKindsDecodeAsAGenericAgent() throws {
        #expect(try RemoteJSON.decode(RemoteSessionKind.self, from: Data(#""gemini""#.utf8)) == .agent)
        #expect(try RemoteJSON.decode(RemoteSessionKind.self, from: Data(#""opencode""#.utf8)) == .opencode)
        #expect(String(decoding: try RemoteJSON.encode(RemoteSessionKind.opencode), as: UTF8.self) == #""opencode""#)
        let session = SessionSummary(id: UUID(), projectID: UUID(), folderID: UUID(), title: "Task", kind: .claude, state: .running, checkoutPath: "/repo", createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0))
        let newer = String(decoding: try RemoteJSON.encode(session), as: UTF8.self).replacingOccurrences(of: #""claude""#, with: #""gemini""#)
        #expect(try RemoteJSON.decode(SessionSummary.self, from: Data(newer.utf8)).kind == .agent)
    }

    @Test func clientsWithoutOpenSessionKindsSeeUnknownKindsAsShell() throws {
        #expect(RemoteProtocol.capabilities.contains(RemoteProtocol.openSessionKinds))
        #expect(RemoteProtocol.capabilities.contains(RemoteProtocol.keepAwake))
        let date = Date(timeIntervalSince1970: 0)
        func session(_ kind: RemoteSessionKind) -> SessionSummary {
            SessionSummary(id: UUID(), projectID: UUID(), folderID: UUID(), title: "Task", kind: kind, state: .running, checkoutPath: "/repo", createdAt: date, updatedAt: date)
        }
        let presets = [PresetSummary(id: UUID(), name: "OpenCode", kind: .opencode), PresetSummary(id: UUID(), name: "Claude", kind: .claude)]
        let project = ProjectSummary(id: UUID(), name: "P", archived: false, groups: [], presets: presets, folders: [])
        let inventory = InventorySnapshot(revision: 3, hostName: "Mac", projects: [project], sessions: [session(.opencode), session(.agent), session(.codex), session(.shell)], generatedAt: date)

        #expect(inventory.compatible(withClientCapabilities: RemoteProtocol.capabilities) == inventory)
        let legacy = inventory.compatible(withClientCapabilities: ["terminal.binary.v1", "launch.worktree.v1", "inventory.v1", "progress.v1"])
        #expect(legacy.sessions.map(\.kind) == [.shell, .shell, .codex, .shell])
        #expect(legacy.projects[0].presets.map(\.kind) == [.shell, .claude])
        #expect(legacy.revision == 3 && legacy.sessions.map(\.id) == inventory.sessions.map(\.id))
        // What an old build decodes: its strict enum knows only these kinds.
        enum StrictKind: String, Decodable { case codex, claude, shell }
        struct StrictSession: Decodable { var kind: StrictKind }
        struct StrictPreset: Decodable { var kind: StrictKind }
        struct StrictProject: Decodable { var presets: [StrictPreset] }
        struct StrictInventory: Decodable { var projects: [StrictProject]; var sessions: [StrictSession] }
        #expect(throws: (any Error).self) { try RemoteJSON.decode(StrictInventory.self, from: RemoteJSON.encode(inventory)) }
        #expect(try RemoteJSON.decode(StrictInventory.self, from: RemoteJSON.encode(legacy)).sessions.count == 4)
    }

    @Test func inventoryKeepAwakeStatusIsCapabilityGatedAndLegacyDecodingStillWorks() throws {
        let status = KeepAwakeStatus(settings: KeepAwakeSettings(automatic: true, waitingMinutes: 60), manualUntil: Date(timeIntervalSince1970: 5_000), qualifyingAgents: 3, assertionHeld: true)
        let inventory = InventorySnapshot(revision: 1, hostName: "Mac", generatedAt: Date(timeIntervalSince1970: 4_000), keepAwake: status)

        #expect(inventory.compatible(withClientCapabilities: RemoteProtocol.capabilities).keepAwake == status)
        let legacy = inventory.compatible(withClientCapabilities: ["inventory.v1"])
        #expect(legacy.keepAwake == nil)
        #expect(!String(decoding: try RemoteJSON.encode(legacy), as: UTF8.self).contains("keepAwake"))

        let oldJSON = Data(#"{"revision":1,"hostName":"Mac","projects":[],"sessions":[],"generatedAt":"1970-01-01T01:06:40Z"}"#.utf8)
        #expect(try RemoteJSON.decode(InventorySnapshot.self, from: oldJSON).keepAwake == nil)
    }

    @Test func removalsAskedByAnotherSessionReachOnlyClientsThatWordThem() throws {
        let own = WorktreeRemovalRequest(sessionID: UUID(), sessionTitle: "Agent", worktreeID: UUID(), path: "/repo/.worktrees/a", branch: "a", branchOutcome: nil, lost: [])
        let others = WorktreeRemovalRequest(sessionID: UUID(), sessionTitle: "Worker", requesterTitle: "Main", worktreeID: UUID(), path: "/repo/.worktrees/b", branch: "b", branchOutcome: nil, lost: [])
        let inventory = InventorySnapshot(revision: 1, hostName: "Mac", generatedAt: Date(timeIntervalSince1970: 4_000), worktreeRemovalRequests: [own, others])
        #expect(RemoteProtocol.capabilities.contains(RemoteProtocol.worktreeRemovalByOthers))
        #expect(inventory.compatible(withClientCapabilities: RemoteProtocol.capabilities).worktreeRemovalRequests == [own, others])
        #expect(inventory.compatible(withClientCapabilities: [RemoteProtocol.worktreeRemovalPrompt]).worktreeRemovalRequests == [own])
        #expect(others.endingTitles == ["Worker"] && !own.askedByAnotherSession)
        let decoded = try RemoteJSON.decode(WorktreeRemovalRequest.self, from: RemoteJSON.encode(others))
        #expect(decoded.requesterTitle == "Main" && decoded.askedByAnotherSession)
    }

    @Test func worktreeRemovalRequestsAreCapabilityGatedAndOptionalFromOlderMacs() throws {
        let request = WorktreeRemovalRequest(sessionID: UUID(), sessionTitle: "Agent", worktreeID: UUID(), path: "/repo/.worktrees/a", branch: "a",
                                             branchOutcome: "Branch a is kept.", lost: ["1 commit not pushed"], requestedAt: Date(timeIntervalSince1970: 10))
        let inventory = InventorySnapshot(revision: 1, hostName: "Mac", generatedAt: Date(timeIntervalSince1970: 4_000), worktreeRemovalRequests: [request])

        #expect(RemoteProtocol.capabilities.contains(RemoteProtocol.worktreeRemovalPrompt))
        #expect(try RemoteJSON.decode(InventorySnapshot.self, from: RemoteJSON.encode(inventory)) == inventory)
        #expect(inventory.compatible(withClientCapabilities: RemoteProtocol.capabilities).worktreeRemovalRequests == [request])
        let legacy = inventory.compatible(withClientCapabilities: ["inventory.v1"])
        #expect(legacy.worktreeRemovalRequests == nil)
        #expect(!String(decoding: try RemoteJSON.encode(legacy), as: UTF8.self).contains("worktreeRemovalRequests"))

        let oldJSON = Data(#"{"revision":1,"hostName":"Mac","projects":[],"sessions":[],"generatedAt":"1970-01-01T01:06:40Z"}"#.utf8)
        #expect(try RemoteJSON.decode(InventorySnapshot.self, from: oldJSON).worktreeRemovalRequests == nil)
    }

    @Test func progressIsOptionalForOlderInventoriesAndRoundTripsSeparately() throws {
        let session = SessionSummary(id: UUID(), projectID: UUID(), folderID: UUID(), title: "Task", kind: .codex, state: .running, checkoutPath: "/repo", createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0))
        let legacy = try RemoteJSON.encode(session)
        #expect(try RemoteJSON.decode(SessionSummary.self, from: legacy).progress == nil)
        var updated = session
        updated.progress = SessionProgressSummary(title: "Task", now: "Building", percentComplete: 40)
        #expect(try RemoteJSON.decode(SessionSummary.self, from: RemoteJSON.encode(updated)) == updated)
        let request = RemoteOperation.getSessionProgress(SessionProgressRequest(sessionID: session.id))
        #expect(try RemoteJSON.decode(RemoteOperation.self, from: RemoteJSON.encode(request)) == request)
        let result = RemoteResult.sessionProgress(SessionProgressPanel(sessionID: session.id, summary: updated.progress!, json: "{}", html: "<html>Panel</html>"))
        #expect(try RemoteJSON.decode(RemoteResult.self, from: RemoteJSON.encode(result)) == result)
    }


    @Test func documentOperationsAndResultsRoundTrip() throws {
        let sessionID = UUID()
        let list = RemoteOperation.listSessionDocuments(SessionDocumentsRequest(sessionID: sessionID))
        #expect(list.kind == "listSessionDocuments")
        #expect(try RemoteJSON.decode(RemoteOperation.self, from: RemoteJSON.encode(list)) == list)
        let read = RemoteOperation.readDocument(DocumentReadRequest(sessionID: nil, path: "~/notes.md", knownVersion: "1-2-3-4"))
        #expect(read.kind == "readDocument")
        #expect(try RemoteJSON.decode(RemoteOperation.self, from: RemoteJSON.encode(read)) == read)
        let documents = RemoteResult.sessionDocuments(SessionDocumentList(sessionID: sessionID, documents: [
            SessionDocument(path: "/repo/plan.md", displayPath: "plan.md", sources: [.mentioned, .changed], modifiedAt: Date(timeIntervalSince1970: 100), size: 42)
        ]))
        #expect(documents.kind == "sessionDocuments")
        #expect(try RemoteJSON.decode(RemoteResult.self, from: RemoteJSON.encode(documents)) == documents)
        for text in [Optional("# Title"), nil] {
            let content = RemoteResult.document(DocumentContent(requestedPath: "plan.md", path: "/repo/plan.md", version: "1-2-3-4", modifiedAt: Date(timeIntervalSince1970: 100), size: 7, text: text))
            #expect(content.kind == "document")
            #expect(try RemoteJSON.decode(RemoteResult.self, from: RemoteJSON.encode(content)) == content)
        }
        #expect(RemoteProtocol.capabilities.contains(RemoteProtocol.documents))
        #expect(RemoteProtocol.documents == "documents.v1")
    }

    @Test func documentChunkOperationAndResultRoundTrip() throws {
        let read = RemoteOperation.readDocumentChunk(DocumentChunkRequest(sessionID: UUID(), path: "shot.png", offset: 1_048_576, knownVersion: "1-2-3-4"))
        #expect(read.kind == "readDocumentChunk")
        #expect(try RemoteJSON.decode(RemoteOperation.self, from: RemoteJSON.encode(read)) == read)
        for data in [Optional(Data([0x89, 0x50, 0x4E, 0x47])), nil] {
            let chunk = RemoteResult.documentChunk(DocumentChunk(requestedPath: "shot.png", path: "/repo/shot.png", version: "1-2-3-4",
                                                                 modifiedAt: Date(timeIntervalSince1970: 100), size: 4, offset: 0, data: data))
            #expect(chunk.kind == "documentChunk")
            #expect(try RemoteJSON.decode(RemoteResult.self, from: RemoteJSON.encode(chunk)) == chunk)
        }
        // A full chunk, base64-encoded in its envelope, still fits in one frame.
        let full = RemoteResult.documentChunk(DocumentChunk(requestedPath: "a", path: "/a", version: "v", modifiedAt: Date(), size: 1,
                                                            offset: 0, data: Data(count: DocumentChunkRequest.chunkBytes)))
        #expect(try RemoteJSON.encode(full).count < Int(RemoteFraming.maxPayloadBytes))
        #expect(RemoteProtocol.capabilities.contains(RemoteProtocol.documentChunks))
        #expect(DocumentKind(path: "/a/Shot.PNG") == .image && DocumentKind(path: "plan.md") == .markdown && DocumentKind(path: "x.svg") == .text)
    }

    @Test(arguments: [
        (RemoteSessionState.starting, true),
        (.running, true),
        (.needsAttention, true),
        (.turnFinished, true),
        (.activityUnknown, true),
        (.exited, false),
        (.failed, false),
        (.interrupted, false)
    ])
    func isLiveTruthTable(state: RemoteSessionState, expectedIsLive: Bool) {
        #expect(state.isLive == expectedIsLive)
    }

    @Test func isLiveTruthTableCoversAllCases() {
        let coveredCases: Set<RemoteSessionState> = [
            .starting, .running, .needsAttention, .turnFinished, .activityUnknown,
            .exited, .failed, .interrupted
        ]
        #expect(coveredCases == Set(RemoteSessionState.allCases))
    }

    @Test func checkoutSummaryIdIsPath() {
        let checkout = CheckoutSummary(
            kind: .worktree,
            branch: "feature/x",
            path: "/tmp/checkout/feature-x",
            availability: .available
        )
        #expect(checkout.id == checkout.path)
    }

    @Test func branchSlugsKeepASCIILettersAndDigitsJoinedBySingleHyphens() {
        #expect(WorktreeCreationSpec.branchSlug(from: "Fix: the Login  flow!") == "fix-the-login-flow")
        #expect(WorktreeCreationSpec.branchSlug(from: "  Café 2.0 ") == "caf-2-0")
        #expect(WorktreeCreationSpec.branchSlug(from: "---") == "")
    }

    @Test func foldersNestInTheirSidebarGroupsAndOlderMacsStayFlat() throws {
        let work = RepositoryGroupSummary(id: UUID(), name: "Work")
        let clients = RepositoryGroupSummary(id: UUID(), name: "Clients", parentID: work.id)
        func folder(_ name: String, in group: RepositoryGroupSummary? = nil) -> FolderSummary {
            FolderSummary(id: UUID(), name: name, path: "/\(name)", isRepository: true, availability: .available, repositoryGroupID: group?.id)
        }
        let a = folder("a"), b = folder("b", in: clients), c = folder("c", in: work), d = folder("d")
        let project = ProjectSummary(id: UUID(), name: "P", folders: [a, b, c, d], repositoryGroups: [work, clients])
        #expect(project.folderOutline == [.folder(a), .group(work, [.group(clients, [.folder(b)]), .folder(c)]), .folder(d)])
        #expect(project.groupPath(of: b) == [work, clients])

        var json = try JSONSerialization.jsonObject(with: RemoteJSON.encode(project)) as! [String: Any]
        json.removeValue(forKey: "repositoryGroups")
        let older = try RemoteJSON.decode(ProjectSummary.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(older.folderOutline.map(\.id) == [a, b, c, d].map(\.id))
    }
}
