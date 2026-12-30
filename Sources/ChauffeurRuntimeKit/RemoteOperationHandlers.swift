import Foundation
import ChauffeurCore
import ChauffeurRemoteProtocol

/// Translates mobile remote operations into runtime calls. Connection-level
/// operations (hello, pair, terminal attachment) belong to the listener; this
/// actor owns inventory, worktree previews and idempotent launches.
public actor RemoteOperationHandlers {
    private let runtime: RuntimeCoordinator
    private let journal: RemoteOperationJournal
    /// The data root; plugin files live in its `plugins` folder.
    private let root: URL
    private let hostName: String
    private let isAttached: @Sendable (UUID) async -> Bool
    private let uploads: RemoteUploadStore
    private var journalLoaded = false
    /// Launches still running on this actor, by operation key.
    private var tasks: [UUID: Task<OperationStatus, Never>] = [:]
    private var revision: UInt64 = 0
    private var lastDigest: String?

    public init(runtime: RuntimeCoordinator, root: URL, hostName: String, uploads: RemoteUploadStore = RemoteUploadStore(),
                isAttached: @escaping @Sendable (UUID) async -> Bool = { _ in false }) {
        self.runtime = runtime
        self.uploads = uploads
        self.journal = RemoteOperationJournal(root: root)
        self.root = root
        self.hostName = hostName
        self.isAttached = isAttached
    }

    // MARK: - Dispatch

    /// Handles every operation except hello, pair, attachTerminal, terminalResize
    /// and detachTerminal, which the listener layer owns.
    public func handle(_ operation: RemoteOperation, deviceID: UUID) async -> Result<RemoteResult, RemoteError> {
        switch operation {
        case .hello, .pair, .attachTerminal, .terminalResize, .detachTerminal, .setNetworkSharing, .answerDeviceRequest:
            return .failure(RemoteError(code: "unsupported_operation", message: "\(operation.kind) is handled by the connection layer"))
        case .uploadFileChunk(let chunk):
            do { return .success(.uploadedFile(try await uploads.receive(chunk, deviceID: deviceID))) }
            catch { return .failure(Self.remoteError(error)) }
        case .getKeepAwake:
            return .success(.keepAwake(await runtime.keepAwakeStatus()))
        case .setKeepAwakeSettings(let settings):
            do { return .success(.keepAwake(try await runtime.setKeepAwakeSettings(settings))) }
            catch { return .failure(Self.remoteError(error)) }
        case .setKeepAwakeTimer(let request):
            do { return .success(.keepAwake(try await runtime.setKeepAwakeTimer(request))) }
            catch { return .failure(Self.remoteError(error)) }
        case .listInventory:
            // `sinceRevision` is accepted but the full inventory is always returned for now.
            do { return .success(.inventory(try await inventory())) }
            catch { return .failure(Self.remoteError(error)) }
        case .getSessionProgress(let request):
            do {
                let snapshot = try await runtime.snapshot().decode(RemoteInventoryBuilder.RuntimeSnapshotView.self)
                guard let session = snapshot.sessions.first(where: { $0.id == request.sessionID }) else {
                    throw ChauffeurError("missing_session", "This session no longer exists on the Mac")
                }
                let panel = try await Task.detached(priority: .utility) { try RemoteProgressReader.panel(session: session) }.value
                return .success(.sessionProgress(panel))
            } catch { return .failure(Self.remoteError(error)) }
        case .listSessionDocuments(let request):
            do {
                let view = try await runtime.snapshot().decode(RemoteInventoryBuilder.RuntimeSnapshotView.self)
                guard let session = view.sessions.first(where: { $0.id == request.sessionID }) else {
                    throw ChauffeurError("missing_session", "This session no longer exists on the Mac")
                }
                let documents = await SessionDocumentInventory.build(session: session, terminals: runtime.terminals, scrollbackLines: view.settings?.scrollbackLines ?? RetentionSettings().scrollbackLines)
                return .success(.sessionDocuments(SessionDocumentList(sessionID: session.id, documents: documents)))
            } catch { return .failure(Self.remoteError(error)) }
        case .readDocument(let request):
            do {
                let (workingDirectory, additionalPaths) = try await documentBases(sessionID: request.sessionID)
                let content = try await Task.detached(priority: .utility) { () throws -> DocumentContent in
                    let path = DocumentFiles.resolve(request.path, workingDirectory: workingDirectory, additionalPaths: additionalPaths)
                    let stat = try DocumentFiles.stat(path: path)
                    if request.knownVersion == stat.version {
                        return DocumentContent(requestedPath: request.path, path: path, version: stat.version, modifiedAt: stat.modifiedAt, size: stat.size, text: nil)
                    }
                    let (text, read) = try DocumentFiles.read(path: path)
                    let content = DocumentContent(requestedPath: request.path, path: path, version: read.version, modifiedAt: read.modifiedAt, size: read.size, text: text)
                    // JSON escaping can expand file contents. Leave room for the response envelope.
                    guard try RemoteJSON.encode(RemoteResult.document(content)).count < Int(RemoteFraming.maxPayloadBytes) - 4096 else {
                        throw ChauffeurError("document_too_large", "The document is too large to send to this device.", path: path)
                    }
                    return content
                }.value
                return .success(.document(content))
            } catch { return .failure(Self.remoteError(error)) }
        case .readDocumentChunk(let request):
            do {
                let (workingDirectory, additionalPaths) = try await documentBases(sessionID: request.sessionID)
                let chunk = try await Task.detached(priority: .utility) { () throws -> DocumentChunk in
                    let path = DocumentFiles.resolve(request.path, workingDirectory: workingDirectory, additionalPaths: additionalPaths)
                    let limit = DocumentChunkRequest.maxTotalBytes
                    if request.offset == 0, let known = request.knownVersion {
                        // The reader polls with its last version; an unchanged file costs one stat.
                        let stat = try DocumentFiles.stat(path: path, limit: limit)
                        if stat.version == known {
                            return DocumentChunk(requestedPath: request.path, path: path, version: stat.version, modifiedAt: stat.modifiedAt,
                                                 size: Int64(stat.size), offset: 0, data: nil)
                        }
                    }
                    let (data, stat) = try DocumentFiles.readChunk(path: path, offset: request.offset, length: DocumentChunkRequest.chunkBytes, limit: limit)
                    return DocumentChunk(requestedPath: request.path, path: path, version: stat.version, modifiedAt: stat.modifiedAt,
                                         size: Int64(stat.size), offset: request.offset, data: data)
                }.value
                return .success(.documentChunk(chunk))
            } catch { return .failure(Self.remoteError(error)) }
        case .listSessionPlugins(let request):
            do {
                let (folderPath, workingDirectory) = try await pluginContext(sessionID: request.sessionID)
                let (plugins, failures) = PluginCatalog.load(root: root)
                for failure in failures { await runtime.record(failure) }
                let views = PluginCatalog.summaries(plugins, folderPath: folderPath, workingDirectory: workingDirectory)
                return .success(.sessionPlugins(SessionPluginList(sessionID: request.sessionID, views: views)))
            } catch { return .failure(Self.remoteError(error)) }
        case .fetchPluginImage(let request):
            do {
                let (folderPath, workingDirectory) = try await pluginContext(sessionID: request.sessionID)
                // Only a view the session's plugins name: the phone never supplies a URL.
                guard let plugin = PluginCatalog.load(root: root).plugins.first(where: { $0.id == request.pluginID }),
                      PluginCatalog.matches(plugin, folderPath: folderPath, workingDirectory: workingDirectory),
                      let view = plugin.views.first(where: { $0.id == request.viewID }) else {
                    throw ChauffeurError("plugin_missing", "This plugin view is no longer available for the session")
                }
                guard view.kind == PluginViewKind.image else {
                    throw ChauffeurError("plugin_kind_unsupported", "This plugin view is not an image")
                }
                return .success(.pluginImage(try await PluginCatalog.fetchImage(view, pluginID: plugin.id)))
            } catch { return .failure(Self.remoteError(error)) }
        case .readWorktreeChanges(let request):
            do { return .success(.worktreeChanges(try await worktreeChanges(request))) }
            catch { return .failure(Self.remoteError(error)) }
        case .listWorktreeBranches(let request):
            do {
                let params: JSONValue = .object(["projectID": .string(request.projectID.uuidString), "folderID": .string(request.folderID.uuidString)])
                let refs = try await runtime.handle(IPCRequest("listGitRefs", params: params)).decode(GitRefSnapshot.self)
                let store = await runtime.store.current()
                guard let folder = store.projects.first(where: { $0.value.id == request.projectID && !$0.value.archived })?.value.folders.first(where: { $0.id == request.folderID && $0.registered }) else {
                    throw ChauffeurError("missing_folder", "Select an available repository")
                }
                let checkouts = try await runtime.worktrees.inventory(at: folder.canonicalPath)
                let options: [WorktreeBranchOption] = refs.refs.filter { $0.kind == .local }.map { ref -> WorktreeBranchOption in
                    let path = checkouts.first { $0.branch == ref.name }?.path
                    return WorktreeBranchOption(name: ref.name, checkoutPath: path, isCheckedOut: path != nil || ref.isCheckedOutInWorktree || ref.isHEAD)
                }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                return .success(.worktreeBranches(options))
            } catch { return .failure(Self.remoteError(error)) }
        case .previewWorktreeDestination(let request):
            do {
                let params: JSONValue = .object([
                    "projectID": .string(request.projectID.uuidString),
                    "folderID": .string(request.folderID.uuidString),
                    "branch": .string(request.branch)
                ])
                let response = try await runtime.handle(IPCRequest("previewWorktree", params: params))
                guard let path = response["path"].string else { throw ChauffeurError("invalid_response", "The runtime did not return a worktree destination") }
                return .success(.worktreeDestination(WorktreeDestinationPreview(path: path)))
            } catch { return .failure(Self.remoteError(error)) }
        case .resolveTicket(let request):
            do {
                let params: JSONValue = .object([
                    "projectID": .string(request.projectID.uuidString),
                    "folderID": .string(request.folderID.uuidString),
                    "text": .string(request.text)
                ])
                let response = try await runtime.handle(IPCRequest("resolveTicket", params: params))
                let ticket = try response["ticket"] == .null ? nil : response["ticket"].decode(TicketResolution.self)
                return .success(.ticketSuggestion(TicketSuggestionResult(ticket: ticket.map {
                    TicketSuggestion(key: $0.key, number: $0.number, url: $0.url, branch: $0.branch, title: $0.title, task: $0.task)
                })))
            } catch { return .failure(Self.remoteError(error)) }
        case .createGroup(let request):
            do {
                let stored = await runtime.store.reload().projects.first { $0.value.id == request.projectID && !$0.value.archived }
                guard let stored else { throw ChauffeurError("missing_project", "This project no longer exists on the Mac") }
                var project = stored.value
                let groupID = project.addGroup(named: request.name)
                if project != stored.value {
                    project.updatedAt = Date()
                    _ = try await runtime.handle(IPCRequest("saveProject", params: .object(["record": try .from(project), "version": .string(stored.version)])))
                }
                let group = project.groups.first { $0.id == groupID }!
                return .success(.group(GroupSummary(id: group.id, name: group.name, isDefault: group.isDefault)))
            } catch { return .failure(Self.remoteError(error)) }
        case .stopSession(let request):
            do {
                let params: JSONValue = .object(["sessionID": .string(request.sessionID.uuidString), "force": .bool(request.force)])
                _ = try await runtime.handle(IPCRequest("stop", params: params))
                return .success(.ack)
            } catch { return .failure(Self.remoteError(error)) }
        case .resumeSession(let request):
            do {
                let params: JSONValue = .object(["sessionID": .string(request.sessionID.uuidString)])
                _ = try await runtime.handle(IPCRequest(request.restart ? "restartSession" : "resume", params: params))
                return .success(.ack)
            } catch { return .failure(Self.remoteError(error)) }
        case .renameSession(let request):
            do {
                let params: JSONValue = .object(["sessionID": .string(request.sessionID.uuidString), "title": .string(request.title)])
                _ = try await runtime.handle(IPCRequest("renameSession", params: params))
                return .success(.ack)
            } catch { return .failure(Self.remoteError(error)) }
        case .getSuspendPlan(let request):
            do {
                let plan = try await runtime.handle(IPCRequest("suspendPlan", params: .object(["projectID": .string(request.projectID.uuidString)])))
                return .success(.suspendPlan(Self.remotePlan(try plan.decode(ProjectSuspensionPlan.self))))
            } catch { return .failure(Self.remoteError(error)) }
        case .suspendProject(let request):
            do {
                var fields: [String: JSONValue] = ["projectID": .string(request.projectID.uuidString), "interruptBusy": .bool(request.interruptBusy)]
                if let ending = request.endMissingCheckouts { fields["endMissingCheckouts"] = .array(ending.map { .string($0.uuidString) }) }
                let params: JSONValue = .object(fields)
                _ = try await runtime.handle(IPCRequest("suspendProject", params: params))
                return .success(.ack)
            } catch { return .failure(Self.remoteError(error)) }
        case .restoreProject(let request):
            do {
                if let shown = request.shownSessionIDs {
                    let view = try await runtime.snapshot().decode(RemoteInventoryBuilder.RuntimeSnapshotView.self)
                    let suspended = view.sessions.filter { $0.projectID == request.projectID && $0.suspendedAt != nil }.map(\.id)
                    guard Set(suspended) == Set(shown) else {
                        throw ChauffeurError("suspension_changed", "The project's suspended sessions changed. Check the list and restore again")
                    }
                }
                let params: JSONValue = .object(["projectID": .string(request.projectID.uuidString),
                                                 "sessionIDs": .array(request.sessionIDs.map { .string($0.uuidString) })])
                let result = try await runtime.handle(IPCRequest("restoreProject", params: params)).decode(ProjectRestoreResult.self)
                return .success(.restoreResult(RemoteRestoreResult(restored: result.restored, failures: result.failures.map {
                    RemoteRestoreResult.Failure(sessionID: $0.sessionID, title: $0.title, message: $0.message)
                })))
            } catch { return .failure(Self.remoteError(error)) }
        case .answerWorktreeRemoval(let request):
            do {
                _ = try await runtime.handle(IPCRequest("answerWorktreeRemoval", params: .object(["requestID": .string(request.requestID.uuidString), "approve": .bool(request.approve)])))
                return .success(.ack)
            } catch { return .failure(Self.remoteError(error)) }
        case .launch(let request):
            return .success(.operation(await launch(request, deviceID: deviceID)))
        case .getOperationStatus(let request):
            if let status = await operationStatus(key: request.operationKey) { return .success(.operation(status)) }
            return .failure(RemoteError(code: "unknown_operation", message: "No launch with this operation key was recorded on this Mac."))
        }
    }

    // MARK: - Changes

    /// Reads through the same calls as the Mac's Changes view, which check the checkout and the paths asked for.
    private func worktreeChanges(_ request: WorktreeChangesRequest) async throws -> WorktreeChangesReply {
        var params: [String: JSONValue] = ["projectID": .string(request.projectID.uuidString), "folderID": .string(request.folderID.uuidString), "path": .string(request.path)]
        let content: WorktreeChangesReply.Content
        switch request.query {
        case .history(let olderLimit):
            params["olderLimit"] = .number(Double(max(1, min(olderLimit, WorktreeChangesRequest.maxOlderCommits))))
            content = .history(try await runtime.handle(IPCRequest("worktreeHistory", params: .object(params))).decode(WorktreeHistory.self))
        case .changeset(let source):
            params["source"] = try .from(source)
            content = .changeset(try await runtime.handle(IPCRequest("worktreeChangeset", params: .object(params))).decode(Changeset.self))
        case .patch(let file):
            params["file"] = try .from(file)
            content = .patch(try await runtime.handle(IPCRequest("worktreeFilePatch", params: .object(params))).decode(FilePatch.self))
        }
        return try await Task.detached(priority: .utility) { try WorktreeChangesReply(content: content, knownVersion: request.knownVersion) }.value
    }

    // MARK: - Plugins

    /// The session's repository main checkout and launch directory, which decide its plugins.
    private func pluginContext(sessionID: UUID) async throws -> (folderPath: String?, workingDirectory: String) {
        let view = try await runtime.snapshot().decode(RemoteInventoryBuilder.RuntimeSnapshotView.self)
        guard let session = view.sessions.first(where: { $0.id == sessionID }) else {
            throw ChauffeurError("missing_session", "This session no longer exists on the Mac")
        }
        let folder = view.store.projects.first { $0.value.id == session.projectID }?.value.folders.first { $0.id == session.folderID }
        return (folder?.canonicalPath, session.launch.workingDirectory)
    }

    // MARK: - Inventory

    public func inventory() async throws -> InventorySnapshot {
        let snapshot = try await runtime.snapshot()
        let view = try snapshot.decode(RemoteInventoryBuilder.RuntimeSnapshotView.self)
        var attached = Set<UUID>()
        for session in view.sessions where await isAttached(session.id) { attached.insert(session.id) }
        var built = RemoteInventoryBuilder.build(view: view, hostName: hostName, revision: revision, isAttached: { attached.contains($0) })
        let digest = RemoteInventoryBuilder.digest(built)
        if digest != lastDigest { revision += 1; lastDigest = digest }
        built.revision = revision
        return built
    }

    public func currentRevision() -> UInt64 { revision }

    // MARK: - Launch

    public func operationStatus(key: UUID) async -> OperationStatus? {
        await ensureJournalLoaded()
        return await journal.record(for: key)?.status
    }

    /// A lost response can never duplicate work: the same key with the same
    /// fingerprint resolves to the original worktree and session, while a
    /// different fingerprint is refused without touching the runtime.
    public func launch(_ request: LaunchOperationRequest, deviceID: UUID) async -> OperationStatus {
        await ensureJournalLoaded()
        let key = request.operationKey
        let existing = await journal.record(for: key)
        if let existing {
            guard existing.fingerprint == request.fingerprint else {
                return OperationStatus(operationKey: key, phase: .failed, worktreeID: existing.status.worktreeID, sessionID: existing.status.sessionID,
                                       error: RemoteError(code: "operation_conflict", message: "This retry does not match the original request. Start a new launch."), updatedAt: Date())
            }
            if tasks[key] != nil { return existing.status }
            if existing.status.phase == .completed { return existing.status }
            // failed, worktreeReady, or a phase left behind by a previous process: run again.
        }
        let task = Task { await self.perform(request, deviceID: deviceID, previous: existing?.status) }
        tasks[key] = task
        let status = await task.value
        tasks.removeValue(forKey: key)
        return status
    }

    private func perform(_ request: LaunchOperationRequest, deviceID: UUID, previous: OperationStatus?) async -> OperationStatus {
        let key = request.operationKey
        let context = LaunchContext(request: request, deviceID: deviceID, worktreeKey: RemoteOperationKeys.worktreeKey(for: key), sessionKey: RemoteOperationKeys.sessionKey(for: key))
        var status = await persist(context, OperationStatus(operationKey: key, phase: request.newWorktree == nil ? .launching : .creatingWorktree, worktreeID: previous?.worktreeID, updatedAt: Date()))

        let spec = request.launch
        let snapshot = await runtime.store.reload()
        guard let project = snapshot.projects.first(where: { $0.value.id == spec.projectID })?.value else {
            return await fail(context, status, RemoteError(code: "unknown_project", message: "This project no longer exists on the Mac."))
        }
        guard let folder = project.folders.first(where: { $0.id == spec.folderID && $0.registered }) else {
            return await fail(context, status, RemoteError(code: "unknown_folder", message: "This folder is no longer part of the project."))
        }
        let group: AgentGroup?
        if let groupID = spec.groupID { group = project.groups.first { $0.id == groupID && !$0.archived } }
        else { group = project.groups.first { $0.isDefault && !$0.archived } ?? project.groups.first { !$0.archived } }
        guard let group else {
            return await fail(context, status, RemoteError(code: "unknown_group", message: spec.groupID == nil ? "This project has no active group." : "This group is no longer active in the project."))
        }
        var preset: AgentPreset?
        if let presetID = spec.agentPresetID {
            let set = snapshot.presetSets.first { $0.value.id == project.presetSetID }?.value
            preset = set?.archived == false ? snapshot.agents(teamID: project.presetSetID).first { $0.id == presetID } : nil
            guard preset != nil else {
                return await fail(context, status, RemoteError(code: "unknown_preset", message: "This agent preset is no longer available for the project."))
            }
        }

        // Refuse before creating a worktree the launch could never use.
        guard await !runtime.projectIsSuspended(project.id) else {
            return await fail(context, status, RemoteError(code: "project_suspended", message: "This project is suspended. Restore it before starting sessions."))
        }

        var worktreeID = spec.worktreeID
        var branch = spec.worktreeID.flatMap { id in snapshot.worktrees.first { $0.value.id == id }?.value.branch } ?? ""
        do {
            if let newWorktree = request.newWorktree {
                let creation = WorktreeCreationRequest(projectID: project.id, folderID: folder.id, branch: newWorktree.branch, baseRef: newWorktree.baseRef, retryKey: context.worktreeKey, reuseExistingBranch: newWorktree.reuseExistingBranch == true)
                let created = try await runtime.createWorktree(creation).value
                guard created.registered, created.availability == .available else {
                    throw ChauffeurError("worktree_unavailable", "The worktree for this launch was removed. Start a new launch.", path: created.path)
                }
                worktreeID = created.id; branch = created.branch
                status = await persist(context, OperationStatus(operationKey: key, phase: .worktreeReady, worktreeID: created.id, updatedAt: Date()))
            }
            status = await persist(context, OperationStatus(operationKey: key, phase: .launching, worktreeID: worktreeID, updatedAt: Date()))
            let title = spec.title.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            let launchRequest: LaunchRequest
            if let preset {
                launchRequest = LaunchRequest(projectID: project.id, groupID: group.id, presetID: preset.id, folderID: folder.id,
                                              title: title ?? "\(preset.name) · \(folder.name)", worktreeID: worktreeID, additionalFolderIDs: [], task: spec.task,
                                              allowSharedCheckout: request.newWorktree == nil && spec.allowSharedCheckout, coordinationEnabled: spec.coordinationEnabled == true, retryKey: context.sessionKey)
            } else {
                launchRequest = LaunchRequest.shell(projectID: project.id, groupID: group.id, folderID: folder.id,
                                                    title: title ?? "Shell · \(branch.isEmpty ? folder.name : branch)", worktreeID: worktreeID, retryKey: context.sessionKey)
            }
            let session = try await runtime.launch(launchRequest)
            if session.state == .failed {
                // A retry of a launch the runtime already recorded as failed returns that record instead of throwing.
                status.sessionID = session.id
                return await fail(context, status, RemoteError(code: session.failureCode ?? "launch_failed", message: session.error ?? "The session failed to start."))
            }
            return await persist(context, OperationStatus(operationKey: key, phase: .completed, worktreeID: worktreeID, sessionID: session.id, updatedAt: Date()))
        } catch {
            return await fail(context, status, Self.remoteError(error))
        }
    }

    private struct LaunchContext: Sendable {
        var request: LaunchOperationRequest
        var deviceID: UUID
        var worktreeKey: UUID
        var sessionKey: UUID
    }

    /// Records the phase change. The in-memory record is updated even when the
    /// disk write fails, so a retry in this process still resolves correctly.
    private func persist(_ context: LaunchContext, _ status: OperationStatus) async -> OperationStatus {
        try? await journal.upsert(RemoteOperationRecord(key: context.request.operationKey, fingerprint: context.request.fingerprint, deviceID: context.deviceID, status: status, worktreeKey: context.worktreeKey, sessionKey: context.sessionKey))
        return status
    }

    private func fail(_ context: LaunchContext, _ status: OperationStatus, _ error: RemoteError) async -> OperationStatus {
        await persist(context, OperationStatus(operationKey: status.operationKey, phase: .failed, worktreeID: status.worktreeID, sessionID: status.sessionID, error: error, updatedAt: Date()))
    }

    /// Resolves launches the previous process left mid-flight from what the
    /// store now holds: a session means it completed, a worktree alone means the
    /// launch never happened, and nothing means the client must retry.
    public func reconcileAfterRestart() async {
        await ensureJournalLoaded()
        let snapshot = await runtime.store.reload()
        for record in await journal.all() where [.creatingWorktree, .launching].contains(record.status.phase) && tasks[record.key] == nil {
            var updated = record
            updated.status.updatedAt = Date()
            updated.status.error = nil
            if snapshot.sessions.contains(where: { $0.value.id == record.sessionKey }) {
                updated.status.phase = .completed; updated.status.sessionID = record.sessionKey
            } else if snapshot.worktrees.contains(where: { $0.value.id == record.worktreeKey }) {
                updated.status.phase = .worktreeReady; updated.status.worktreeID = record.worktreeKey
            } else {
                updated.status.phase = .failed
                updated.status.error = RemoteError(code: "interrupted", message: "The Mac restarted before this launch finished. Retry to continue.", retryable: true)
            }
            try? await journal.upsert(updated)
        }
    }

    // MARK: - Helpers

    /// The working directory and additional paths that relative document paths resolve against.
    private func documentBases(sessionID: UUID?) async throws -> (String?, [String]) {
        guard let sessionID else { return (nil, []) }
        let view = try await runtime.snapshot().decode(RemoteInventoryBuilder.RuntimeSnapshotView.self)
        guard let session = view.sessions.first(where: { $0.id == sessionID }) else {
            throw ChauffeurError("missing_session", "This session no longer exists on the Mac")
        }
        return (session.launch.workingDirectory, session.launch.additionalPaths)
    }

    private func ensureJournalLoaded() async {
        guard !journalLoaded else { return }
        // A corrupt journal is treated as empty; the next launch rewrites it.
        try? await journal.load()
        journalLoaded = true
    }

    static func remotePlan(_ plan: ProjectSuspensionPlan) -> RemoteSuspendPlan {
        RemoteSuspendPlan(
            projectID: plan.projectID,
            agents: plan.agents.map {
                RemoteSuspendPlan.Agent(sessionID: $0.sessionID, title: $0.title, kind: RemoteInventoryBuilder.kind($0.kind),
                                        conversationRecorded: $0.conversationRecorded, activity: RemoteSuspendPlan.Activity(rawValue: $0.activity.rawValue) ?? .unknown)
            },
            shells: plan.shells.map { RemoteSuspendPlan.Shell(sessionID: $0.sessionID, title: $0.title) },
            blockers: plan.blockers.map { RemoteSuspendPlan.Blocker(sessionID: $0.sessionID, title: $0.title, reason: $0.reason) },
            missingCheckouts: plan.missingCheckouts.map { RemoteSuspendPlan.Shell(sessionID: $0.sessionID, title: $0.title) }
        )
    }

    private static func remoteError(_ error: Error) -> RemoteError {
        if let error = error as? ChauffeurError {
            // Document errors name the resolved host path so the reader can show what was tried.
            let message = error.code.hasPrefix("document_") ? error.errorDescription ?? error.message : error.message
            return RemoteError(code: error.code, message: message, retryable: ["launch_pending", "worktree_pending"].contains(error.code))
        }
        if let error = error as? RemoteError { return error }
        return RemoteError(code: "internal_error", message: error.localizedDescription)
    }
}
