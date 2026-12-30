import Foundation
import Testing
import ChauffeurCore
import ChauffeurRemoteProtocol
@testable import ChauffeurRuntimeKit

struct WorktreeCreationTests {
    @Test func existingBranchRequestsRoundTripAndRetryWithoutRecreating() async throws {
        let fixture = try await Fixture.make(); defer { fixture.cleanup() }
        let branch = try await ProcessRunner.run("/usr/bin/git", ["-C", fixture.repo.path, "branch", "existing"])
        try #require(branch.status == 0)
        var request = fixture.request
        request.branch = "existing"
        request.reuseExistingBranch = true
        let decoded = try JSONCoding.decode(WorktreeCreationRequest.self, from: JSONCoding.encode(request))
        let first = try await fixture.runtime.createWorktree(decoded)
        let retry = try await fixture.runtime.createWorktree(decoded)
        #expect(first.value.id == retry.value.id)
        #expect(first.value.branch == "existing")
        #expect(try await fixture.runtime.worktrees.inventory(at: fixture.repo.path).count == 2)
        request.reuseExistingBranch = nil
        await #expect(throws: ChauffeurError.self) { try await fixture.runtime.createWorktree(request) }
    }

    @Test func setupScriptRunsInsideEachNewWorktree() async throws {
        let fixture = try await Fixture.make(setupScript: #"printf '%s\n%s\n%s\n' "$PWD" "$WORKTREE" "$MAIN_REPO" > .setup-marker"#)
        defer { fixture.cleanup() }
        let created = try await fixture.runtime.createWorktree(fixture.request).value
        let marker = try String(contentsOfFile: created.path + "/.setup-marker", encoding: .utf8)
        #expect(marker == [created.path, created.path, Paths.canonical(fixture.repo.path)].map { $0 + "\n" }.joined())
        #expect(!FileManager.default.fileExists(atPath: fixture.repo.path + "/.setup-marker"))
    }

    @Test func failedSetupKeepsTheRecordedWorktreeAndCanBeRerun() async throws {
        let fixture = try await Fixture.make(setupScript: #"echo run >> "$MAIN_REPO/../setup-runs"; [ -f ready ] || { echo "missing ready file" >&2; exit 3; }"#)
        defer { fixture.cleanup() }
        var request = fixture.request
        request.retryKey = UUID()
        do {
            _ = try await fixture.runtime.createWorktree(request)
            Issue.record("A failing setup script should fail creation")
        } catch let error as ChauffeurError {
            #expect(error.code == "worktree_setup_failed")
            #expect(error.message.contains("status 3") && error.message.contains("missing ready file"))
            #expect(error.path?.hasSuffix("task-fixture") == true)
        }
        let recorded = try #require(await fixture.runtime.store.current().worktrees.first?.value)
        #expect(recorded.id == request.retryKey)
        // The app follows the run by the creation's retry key.
        let run = try #require(await fixture.runtime.snapshot()["worktreeSetups"].decode([WorktreeSetupRun].self).first { $0.id == request.retryKey })
        #expect(run.status == .failed && run.path == recorded.path && run.message?.contains("status 3") == true)
        #expect(try String(contentsOfFile: run.logPath, encoding: .utf8).contains("missing ready file"))
        // A retry returns the retained checkout without running setup again.
        #expect(try await fixture.runtime.createWorktree(request).value.id == recorded.id)
        let runs = fixture.root.appendingPathComponent("setup-runs")
        #expect(try String(contentsOf: runs, encoding: .utf8) == "run\n")
        func rerun(_ path: String) async throws {
            _ = try await fixture.runtime.handle(IPCRequest("runWorktreeSetup", params: .object([
                "projectID": .string(fixture.project.id.uuidString), "folderID": .string(fixture.project.folders[0].id.uuidString), "path": .string(path)
            ])))
        }
        FileManager.default.createFile(atPath: recorded.path + "/ready", contents: nil)
        try await rerun(recorded.path)
        #expect(try String(contentsOf: runs, encoding: .utf8) == "run\nrun\n")
        do {
            try await rerun(fixture.repo.path)
            Issue.record("The main checkout is not a worktree to set up")
        } catch let error as ChauffeurError { #expect(error.code == "missing_worktree") }
    }

    @Test func createdWorktreeIsListedBeforeItsSetupFinishes() async throws {
        let fixture = try await Fixture.make(setupScript: #"while [ ! -f "$MAIN_REPO/../release-setup" ]; do sleep 0.05; done"#)
        defer { fixture.cleanup() }
        // The app only offers creation once a scan has listed the repository.
        await fixture.runtime.reconcileWorktrees()
        let creation = Task { try await fixture.runtime.createWorktree(fixture.request) }
        defer { creation.cancel() }
        var listed: GitWorktree?
        for _ in 0..<100 where listed == nil {
            let inventories = try await fixture.runtime.snapshot()["repositoryInventories"].decode([RepositoryInventory].self)
            listed = inventories.observation(for: Paths.canonical(fixture.repo.path))?.entries.first { $0.branch == "task/fixture" }
            if listed == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        let entry = try #require(listed)
        #expect(entry.availability == .available && entry.hasUncommittedChanges == false)
        let runs = try await fixture.runtime.snapshot()["worktreeSetups"].decode([WorktreeSetupRun].self)
        #expect(runs.map(\.status) == [.running] && runs.first?.path == entry.path)
        FileManager.default.createFile(atPath: fixture.root.appendingPathComponent("release-setup").path, contents: nil)
        #expect(try await creation.value.value.path == entry.path)
    }

    @Test func foldersWithoutSetupScriptDecodeFromEarlierRecords() throws {
        let encoded = try JSONCoding.encode(ProjectFolder(path: "/tmp/example"))
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "worktreeSetupScript")
        let folder = try JSONCoding.decode(ProjectFolder.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(folder.worktreeSetupScript == nil && !folder.hasWorktreeSetupScript)
    }

    @Test func changesAreServedForListedCheckoutsOnly() async throws {
        let fixture = try await Fixture.make(); defer { fixture.cleanup() }
        let created = try await fixture.runtime.createWorktree(fixture.request).value
        try Data("one\n".utf8).write(to: URL(fileURLWithPath: created.path + "/loose.txt"))
        await fixture.runtime.reconcileWorktrees()
        func call<T: Decodable>(_ method: String, _ extra: [String: JSONValue], path: String, as type: T.Type) async throws -> T {
            let params = ["projectID": .string(fixture.project.id.uuidString), "folderID": .string(fixture.project.folders[0].id.uuidString), "path": .string(path)].merging(extra) { $1 }
            return try await fixture.runtime.handle(IPCRequest(method, params: .object(params))).decode(type)
        }
        let history = try await call("worktreeHistory", [:], path: created.path, as: WorktreeHistory.self)
        #expect(history.baseBranch != nil && history.branchCommits.isEmpty && !history.olderCommits.isEmpty && history.uncommittedFiles >= 1)
        let changes = try await call("worktreeChangeset", ["source": .from(ChangesetSource.uncommitted)], path: created.path, as: Changeset.self)
        let file = try #require(changes.files.first { $0.path == "loose.txt" })
        #expect(try await ParsedDiff(call("worktreeFilePatch", ["file": .from(file)], path: created.path, as: FilePatch.self)).additions == 1)
        do {
            _ = try await call("worktreeHistory", [:], path: fixture.root.path, as: WorktreeHistory.self)
            Issue.record("A folder Git does not list should be rejected")
        } catch let error as ChauffeurError { #expect(error.code == "missing_worktree") }
    }

    @Test func refPickerOperationsResolveRegisteredRepositoriesOnly() async throws {
        let fixture = try await Fixture.make(); defer { fixture.cleanup() }
        let params: JSONValue = .object(["projectID": .string(fixture.project.id.uuidString), "folderID": .string(fixture.project.folders[0].id.uuidString)])
        let refs = try await fixture.runtime.handle(IPCRequest("listGitRefs", params: params)).decode(GitRefSnapshot.self)
        #expect(refs.head != nil)
        for method in ["listGitRefs", "fetchGitRefs", "resolveGitCommit"] {
            let invalid: JSONValue = .object(["projectID": .string(fixture.project.id.uuidString), "folderID": .string(UUID().uuidString), "query": .string("abcd")])
            do {
                _ = try await fixture.runtime.handle(IPCRequest(method, params: invalid))
                Issue.record("An unknown repository should be rejected")
            } catch let error as ChauffeurError { #expect(error.code == "missing_folder") }
        }
    }

    @Test func previewValidatesBranchesAndMatchesCreationAfterPathCollisions() async throws {
        let fixture = try await Fixture.make(); defer { fixture.cleanup() }
        func preview(_ branch: String) async throws -> String {
            let response = try await fixture.runtime.handle(IPCRequest("previewWorktree", params: .object([
                "projectID": .string(fixture.project.id.uuidString),
                "folderID": .string(fixture.project.folders[0].id.uuidString), "branch": .string(branch)
            ])))
            return try #require(response["path"].string)
        }
        for invalid in ["bad branch", "feature/../bad", "main.lock", "@{previous}", "-option", ""] {
            await #expect(throws: ChauffeurError.self) { _ = try await preview(invalid) }
        }
        #expect(await fixture.runtime.store.current().worktrees.isEmpty)
        #expect(try await fixture.runtime.worktrees.inventory(at: fixture.repo.path).count == 1)
        var request = fixture.request
        request.branch = WorktreeBranchName.suggested(from: "Fix login flow")
        let original = try await preview(request.branch)
        try FileManager.default.createDirectory(atPath: original, withIntermediateDirectories: true)
        let previewed = try await preview(request.branch)
        #expect(previewed == original + "-2")
        #expect(!FileManager.default.fileExists(atPath: previewed))
        let created = try await fixture.runtime.createWorktree(request)
        #expect(created.value.branch == "fix-login-flow")
        #expect(created.value.path == previewed)
        #expect(try await fixture.runtime.worktrees.inventory(at: fixture.repo.path).count == 2)
    }

    @Test func concurrentExternalRegistrationReturnsOneRecord() async throws {
        let fixture = try await Fixture.make(); defer { fixture.cleanup() }
        let external = fixture.root.appendingPathComponent("external")
        let created = try await ProcessRunner.run("/usr/bin/git", ["-C", fixture.repo.path, "worktree", "add", "-b", "external", external.path, "HEAD"])
        try #require(created.status == 0)
        let params: JSONValue = .object(["projectID": .string(fixture.project.id.uuidString), "folderID": .string(fixture.project.folders[0].id.uuidString), "path": .string(external.path)])
        let registrations = try await withThrowingTaskGroup(of: UUID.self) { group in
            for _ in 0..<12 {
                group.addTask { try await fixture.runtime.handle(IPCRequest("registerWorktree", params: params)).decode(Stored<Worktree>.self).value.id }
            }
            var values: [UUID] = []
            for try await value in group { values.append(value) }
            return values
        }
        #expect(Set(registrations).count == 1)
        #expect(await fixture.runtime.store.current().worktrees.count == 1)
        #expect(try await fixture.runtime.worktrees.inventory(at: fixture.repo.path).count == 2)
    }

    @Test(arguments: [false, true]) func legacyRepositoryIdentityMigratesAfterRelinkingAMovedRepository(registerFirst: Bool) async throws {
        let fixture = try await Fixture.make(); defer { fixture.cleanup() }
        let stored = try await fixture.runtime.createWorktree(fixture.request)
        var legacy = stored.value
        legacy.repositoryIdentityVersion = nil
        legacy.repositoryID = try await fixture.runtime.worktrees.legacyRepositoryID(at: fixture.repo.path)
        try JSONCoding.encode(legacy).write(to: URL(fileURLWithPath: stored.path), options: .atomic)
        _ = await fixture.runtime.store.reload()
        let moved = fixture.root.appendingPathComponent("moved repo")
        try FileManager.default.moveItem(at: fixture.repo, to: moved)
        let repaired = try await ProcessRunner.run("/usr/bin/git", ["-C", moved.path, "worktree", "repair"])
        try #require(repaired.status == 0)
        let project = try #require(await fixture.runtime.store.current().projects.first)
        var relinked = project.value
        relinked.folders[0].selectedPath = moved.path; relinked.folders[0].canonicalPath = Paths.canonical(moved.path)
        try await fixture.runtime.store.save(relinked, expectedVersion: project.version)
        if registerFirst {
            let registered = try await fixture.runtime.handle(IPCRequest("registerWorktree", params: .object([
                "projectID": .string(project.value.id.uuidString), "folderID": .string(project.value.folders[0].id.uuidString), "path": .string(legacy.path)
            ]))).decode(Stored<Worktree>.self)
            #expect(registered.value.id == legacy.id)
        }
        await fixture.runtime.reconcileWorktrees()
        let trees = await fixture.runtime.store.current().worktrees
        try #require(trees.count == 1)
        let updated = trees[0].value
        #expect(updated.id == legacy.id && updated.path == legacy.path && updated.baseCommit == legacy.baseCommit && updated.managed)
        #expect(updated.repositoryID == stored.value.repositoryID && updated.repositoryIdentityVersion == CheckoutIdentity.currentVersion)
        #expect(updated.repositoryPath == Paths.canonical(moved.path) && updated.availability == .available)
        let reopened = try fixture.reopen(); try await reopened.start()
        #expect(await reopened.store.current().worktrees.first?.value == updated)
        _ = try await reopened.handle(IPCRequest("removeWorktree", params: .object(["worktreeID": .string(updated.id.uuidString)])))
        #expect(!FileManager.default.fileExists(atPath: updated.path))
    }

    @Test(arguments: [false, true]) func legacyRecordWithoutCheckoutIdentityUpgradesAtItsOriginalPathOnly(observeFromLinkedCheckout: Bool) async throws {
        let fixture = try await Fixture.make(); defer { fixture.cleanup() }
        let stored = try await fixture.runtime.createWorktree(fixture.request)
        var legacy = stored.value
        legacy.repositoryIdentityVersion = nil; legacy.gitIdentity = nil
        legacy.repositoryID = try await fixture.runtime.worktrees.legacyRepositoryID(at: fixture.repo.path)
        try JSONCoding.encode(legacy).write(to: URL(fileURLWithPath: stored.path), options: .atomic)
        _ = await fixture.runtime.store.reload()
        if observeFromLinkedCheckout {
            let project = try #require(await fixture.runtime.store.current().projects.first)
            var linked = project.value
            linked.folders[0].selectedPath = legacy.path; linked.folders[0].canonicalPath = legacy.path
            try await fixture.runtime.store.save(linked, expectedVersion: project.version)
        }
        await fixture.runtime.reconcileWorktrees()
        let upgraded = try #require(await fixture.runtime.store.current().worktrees.first?.value)
        #expect(upgraded.id == stored.value.id && upgraded.repositoryID == stored.value.repositoryID && upgraded.gitIdentity == stored.value.gitIdentity)
        #expect(upgraded.repositoryIdentityVersion == CheckoutIdentity.currentVersion && upgraded.availability == .available)
        // Once migrated, a repository identity cannot be changed or downgraded.
        var changed = upgraded; changed.repositoryID = UUID()
        await #expect(throws: ChauffeurError.self) { try await fixture.runtime.store.save(changed) }
        changed = upgraded; changed.repositoryIdentityVersion = nil
        await #expect(throws: ChauffeurError.self) { try await fixture.runtime.store.save(changed) }
        var unknown = legacy; unknown.repositoryPath = fixture.root.appendingPathComponent("unknown").path; unknown.path += "-unknown"
        #expect(await fixture.runtime.worktrees.reconciled(unknown, inventory: fixture.runtime.worktrees.observe(at: fixture.repo.path)).availability != .available)
    }

    /// Version 1 identities hashed the volume's device number, which macOS
    /// reassigns across restarts. Such records re-link once by path.
    @Test(arguments: [false, true]) func deviceBoundRecordsRelinkByPathOnceAndKeepReplacementProtection(registerFirst: Bool) async throws {
        let fixture = try await Fixture.make(); defer { fixture.cleanup() }
        let stored = try await fixture.runtime.createWorktree(fixture.request)
        var stale = stored.value
        stale.repositoryIdentityVersion = 1; stale.repositoryID = UUID(); stale.gitIdentity = UUID(); stale.availability = .inaccessible
        try JSONCoding.encode(stale).write(to: URL(fileURLWithPath: stored.path), options: .atomic)
        _ = await fixture.runtime.store.reload()
        if registerFirst {
            let registered = try await fixture.runtime.handle(IPCRequest("registerWorktree", params: .object([
                "projectID": .string(fixture.project.id.uuidString), "folderID": .string(fixture.project.folders[0].id.uuidString), "path": .string(stale.path)
            ]))).decode(Stored<Worktree>.self)
            #expect(registered.value.id == stale.id)
        }
        await fixture.runtime.reconcileWorktrees()
        let relinked = try #require(await fixture.runtime.store.current().worktrees.first?.value)
        #expect(relinked.id == stale.id && relinked.availability == .available && relinked.repositoryIdentityVersion == CheckoutIdentity.currentVersion)
        #expect(relinked.repositoryID == stored.value.repositoryID && relinked.gitIdentity == stored.value.gitIdentity)
        // After the upgrade, a checkout recreated at the same path is not the same record.
        for args in [["worktree", "remove", relinked.path], ["worktree", "add", "-b", "replacement", relinked.path, "main"]] {
            try #require(try await ProcessRunner.run("/usr/bin/git", ["-C", fixture.repo.path] + args).status == 0)
        }
        #expect(await fixture.runtime.worktrees.reconciled(relinked, inventory: fixture.runtime.worktrees.observe(at: fixture.repo.path)).availability == .missing)
    }

    @Test func deviceBoundRecordWhosePathIsGoneIsMissingAndStaysUnmigrated() async throws {
        let fixture = try await Fixture.make(); defer { fixture.cleanup() }
        var stale = try await fixture.runtime.createWorktree(fixture.request).value
        stale.repositoryIdentityVersion = 1; stale.repositoryID = UUID(); stale.gitIdentity = UUID(); stale.path += "-gone"
        let updated = await fixture.runtime.worktrees.reconciled(stale, inventory: fixture.runtime.worktrees.observe(at: fixture.repo.path))
        #expect(updated.availability == .missing && updated.repositoryIdentityVersion == 1 && updated.repositoryID == stale.repositoryID)
    }

    @Test func sessionsWithDeviceBoundIdentitiesRebindByPathOnStartup() async throws {
        let fixture = try await Fixture.make(); defer { fixture.cleanup() }
        var settings = RetentionSettings(); settings.keepFinishedSessions = true
        _ = try await fixture.runtime.handle(IPCRequest("saveSettings", params: .from(settings)))
        let set = PresetSet(name: "Worktree fixture")
        func session(at path: String) -> Session {
            var launch = LaunchSnapshot(preset: fixture.preset, set: set, executablePath: "/bin/cat", executableVersion: "fixture", workingDirectory: path, additionalPaths: [])
            let stale = CheckoutIdentity(path: path, directoryIdentity: UUID(), gitIdentity: UUID())
            launch.checkoutIdentities = [stale]; launch.gitWorktreeIdentities = [stale.gitIdentity!]
            var value = Session(projectID: fixture.project.id, groupID: fixture.project.groups[0].id, title: "Fixture", launch: launch, folderID: fixture.project.folders[0].id)
            value.state = .exited
            return value
        }
        let present = session(at: Paths.canonical(fixture.repo.path)), gone = session(at: fixture.root.appendingPathComponent("gone").path)
        try await fixture.runtime.store.save(present); try await fixture.runtime.store.save(gone)
        await #expect(throws: ChauffeurError.self) { try await fixture.runtime.worktrees.validateResume(present.launch) }
        let reopened = try fixture.reopen(); try await reopened.start()
        let sessions = await reopened.store.current().sessions.map(\.value)
        let migrated = try #require(sessions.first { $0.id == present.id }).launch
        let current = try await reopened.worktrees.checkoutIdentity(at: fixture.repo.path)
        #expect(migrated.checkoutIdentityVersion == CheckoutIdentity.currentVersion && migrated.checkoutIdentities == [current])
        #expect(migrated.gitWorktreeIdentities == [try #require(current.gitIdentity)])
        try await reopened.worktrees.validateResume(migrated)
        let unmigrated = try #require(sessions.first { $0.id == gone.id }).launch
        #expect(unmigrated.checkoutIdentityVersion == nil && unmigrated.checkoutIdentities == gone.launch.checkoutIdentities)
    }

    @Test func retriesShareOneCheckoutAcrossConcurrentCallsAndRuntimeRestart() async throws {
        let fixture = try await Fixture.make(); defer { fixture.cleanup() }
        async let first = fixture.runtime.createWorktree(fixture.request)
        async let second = fixture.runtime.createWorktree(fixture.request)
        let (a, b) = try await (first, second)
        #expect(a.value.id == fixture.request.retryKey && a.value == b.value)
        #expect(try await fixture.runtime.worktrees.inventory(at: fixture.repo.path).count == 2)
        let reopened = try fixture.reopen()
        try await reopened.start()
        let retry = try await reopened.createWorktree(fixture.request)
        #expect(retry.value.id == a.value.id && retry.value.path == a.value.path)
        var conflicting = fixture.request; conflicting.branch = "another-branch"
        var code: String?
        do { _ = try await reopened.createWorktree(conflicting) } catch let error as ChauffeurError { code = error.code }
        #expect(code == "retry_conflict")
        #expect(try await reopened.worktrees.inventory(at: fixture.repo.path).count == 2)
        // A retry must return the removed record, never recreate its checkout.
        _ = try await reopened.handle(IPCRequest("removeWorktree", params: .object(["worktreeID": .string(a.value.id.uuidString)])))
        #expect(try await reopened.createWorktree(fixture.request).value.registered == false)
        #expect(!FileManager.default.fileExists(atPath: a.value.path))
    }

    @Test func agentFailurePreservesTheCreatedWorktreeAndItsFiles() async throws {
        let fixture = try await Fixture.make(); defer { fixture.cleanup() }
        let tree = try await fixture.runtime.createWorktree(fixture.request).value
        let marker = URL(fileURLWithPath: tree.path).appendingPathComponent("retained.txt")
        try Data("Keep my changes".utf8).write(to: marker)
        let request = LaunchRequest(projectID: fixture.project.id, groupID: fixture.project.groups[0].id, presetID: fixture.preset.id, folderID: fixture.project.folders[0].id, title: "Failed fixture", worktreeID: tree.id, coordinationEnabled: false)
        await #expect(throws: ChauffeurError.self) { try await fixture.runtime.launch(request) }
        let sessions = try await fixture.runtime.snapshot()["sessions"].decode([Session].self)
        #expect(sessions.count == 1 && sessions[0].state == .failed && sessions[0].worktreeID == tree.id)
        #expect(try String(contentsOf: marker, encoding: .utf8) == "Keep my changes")
        #expect(try await fixture.runtime.createWorktree(fixture.request).value.id == tree.id)
        #expect(try await fixture.runtime.worktrees.inventory(at: fixture.repo.path).count == 2)
    }

    @Test func legacyCreateRequestsAndRecordsRemainReadable() async throws {
        let fixture = try await Fixture.make(); defer { fixture.cleanup() }
        let params: JSONValue = .object(["projectID": .string(fixture.project.id.uuidString), "folderID": .string(fixture.project.folders[0].id.uuidString), "branch": .string("legacy"), "baseRef": .string("HEAD")])
        #expect(try params.decode(WorktreeCreationRequest.self).retryKey == nil)
        let stored = try await fixture.runtime.handle(IPCRequest("createWorktree", params: params)).decode(Stored<Worktree>.self)
        #expect(stored.value.creationRequestFingerprint == nil)
        #expect(try JSONCoding.decode(Worktree.self, from: JSONCoding.encode(stored.value)).id == stored.value.id)
    }

    @Test func deletingAWorktreeRemovesItsCheckoutRecordsAndFinishedHistory() async throws {
        let fixture = try await Fixture.make(); defer { fixture.cleanup() }
        let folder = fixture.project.folders[0]
        let external = fixture.root.appendingPathComponent("external")
        try #require(try await ProcessRunner.run("/usr/bin/git", ["-C", fixture.repo.path, "worktree", "add", "-b", "external", external.path, "HEAD"]).status == 0)
        let params: JSONValue = .object(["projectID": .string(fixture.project.id.uuidString), "folderID": .string(folder.id.uuidString), "path": .string(external.path)])
        // Launching records the worktree on demand; the missing CLI leaves a failed session behind.
        let registered = try await fixture.runtime.handle(IPCRequest("registerWorktree", params: params)).decode(Stored<Worktree>.self).value
        let launch = LaunchRequest(projectID: fixture.project.id, groupID: fixture.project.groups[0].id, presetID: fixture.preset.id, folderID: folder.id, title: "Doomed", worktreeID: registered.id, coordinationEnabled: false)
        await #expect(throws: ChauffeurError.self) { _ = try await fixture.runtime.launch(launch) }
        var snapshot = await fixture.runtime.store.reload()
        #expect(snapshot.sessions.count == 1 && snapshot.sessions[0].value.state == .failed)
        // A commit the main branch lacks is reported before deletion and in the scanned inventory.
        try #require(try await ProcessRunner.run("/usr/bin/git", ["-C", external.path, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m", "Unique"]).status == 0)
        var preview = try await fixture.runtime.handle(IPCRequest("previewWorktreeDeletion", params: params)).decode(WorktreeDeletionPreview.self)
        #expect(preview == WorktreeDeletionPreview(hasChanges: false, unmergedCommits: 1, baseBranch: "main", changedFiles: []))
        let inventories = try await fixture.runtime.handle(IPCRequest("refreshWorktrees")).decode([RepositoryInventory].self)
        let scanned = inventories.flatMap(\.entries).first { $0.path == Paths.canonical(external.path) }
        #expect(scanned?.unmergedCommits == 1 && scanned?.baseBranch == "main" && scanned?.hasUncommittedChanges == false)
        #expect(inventories.flatMap(\.entries).first { $0.path == Paths.canonical(fixture.repo.path) }?.hasUncommittedChanges == false)
        try #require(try await ProcessRunner.run("/usr/bin/git", ["-C", fixture.repo.path, "merge", "--ff-only", "external"]).status == 0)
        preview = try await fixture.runtime.handle(IPCRequest("previewWorktreeDeletion", params: params)).decode(WorktreeDeletionPreview.self)
        #expect(preview.unmergedCommits == 0 && preview.remoteBranch == nil && preview.unpushedCommits == nil)
        // Untracked files refuse the deletion and keep everything in place.
        let marker = external.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: marker)
        var code: String?
        do { _ = try await fixture.runtime.handle(IPCRequest("deleteWorktree", params: params)) } catch let error as ChauffeurError { code = error.code }
        #expect(code == "dirty_worktree")
        snapshot = await fixture.runtime.store.reload()
        #expect(FileManager.default.fileExists(atPath: marker.path) && snapshot.sessions.count == 1 && snapshot.worktrees.count == 1)
        preview = try await fixture.runtime.handle(IPCRequest("previewWorktreeDeletion", params: params)).decode(WorktreeDeletionPreview.self)
        #expect(preview.hasChanges && preview.items(branch: "external", finishedSessions: 1, checkoutMissing: false, deletingBranch: true).filter { $0.severity == .loss }.count == 1)
        #expect(preview.changedFiles == [.init(path: "keep.txt", status: "??")])
        let confirmed: JSONValue = .object(["projectID": .string(fixture.project.id.uuidString), "folderID": .string(folder.id.uuidString), "path": .string(external.path), "discardChanges": .bool(true)])
        let result = try await fixture.runtime.handle(IPCRequest("deleteWorktree", params: confirmed))
        #expect(result["deletedCheckout"].bool == true && result["deletedSessions"].int == 1 && result["deletedRecords"].int == 1)
        snapshot = await fixture.runtime.store.reload()
        #expect(!FileManager.default.fileExists(atPath: external.path))
        #expect(snapshot.sessions.isEmpty && snapshot.worktrees.isEmpty)
        #expect(try await fixture.runtime.worktrees.inventory(at: fixture.repo.path).count == 1)
        #expect(try await fixture.runtime.snapshot()["sessions"].array.isEmpty)
        // The deleted checkout leaves the published inventory with the reply, before any rescan.
        let published = try await fixture.runtime.snapshot()["repositoryInventories"].decode([RepositoryInventory].self)
        #expect(!published.flatMap(\.entries).contains { $0.path == Paths.canonical(external.path) })
        // A branch without unique commits is removed too.
        #expect(try await ProcessRunner.run("/usr/bin/git", ["-C", fixture.repo.path, "show-ref", "--verify", "refs/heads/external"]).status != 0)
        // The main checkout can never be deleted this way.
        let main: JSONValue = .object(["projectID": .string(fixture.project.id.uuidString), "folderID": .string(folder.id.uuidString), "path": .string(fixture.repo.path)])
        await #expect(throws: ChauffeurError.self) { _ = try await fixture.runtime.handle(IPCRequest("deleteWorktree", params: main)) }
    }

    @Test func deletingAMergedWorktreeCanKeepItsBranch() async throws {
        let fixture = try await Fixture.make(); defer { fixture.cleanup() }
        let folder = fixture.project.folders[0]
        let external = fixture.root.appendingPathComponent("kept")
        try #require(try await ProcessRunner.run("/usr/bin/git", ["-C", fixture.repo.path, "worktree", "add", "-b", "kept", external.path, "HEAD"]).status == 0)
        let params: JSONValue = .object(["projectID": .string(fixture.project.id.uuidString), "folderID": .string(folder.id.uuidString), "path": .string(external.path), "keepBranch": .bool(true)])
        let preview = try await fixture.runtime.handle(IPCRequest("previewWorktreeDeletion", params: params)).decode(WorktreeDeletionPreview.self)
        #expect(preview.offersBranchDeletion(branch: "kept", checkoutMissing: false))
        let result = try await fixture.runtime.handle(IPCRequest("deleteWorktree", params: params))
        #expect(result["deletedCheckout"].bool == true && !FileManager.default.fileExists(atPath: external.path))
        #expect(try await ProcessRunner.run("/usr/bin/git", ["-C", fixture.repo.path, "show-ref", "--verify", "refs/heads/kept"]).status == 0)
    }

    @Test func deletingAnUnmergedWorktreeCanForceDeleteItsBranch() async throws {
        let fixture = try await Fixture.make(); defer { fixture.cleanup() }
        let folder = fixture.project.folders[0]
        let external = fixture.root.appendingPathComponent("doomed")
        try #require(try await ProcessRunner.run("/usr/bin/git", ["-C", fixture.repo.path, "worktree", "add", "-b", "doomed", external.path, "HEAD"]).status == 0)
        try #require(try await ProcessRunner.run("/usr/bin/git", ["-C", external.path, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m", "Unique"]).status == 0)
        var params: [String: JSONValue] = ["projectID": .string(fixture.project.id.uuidString), "folderID": .string(folder.id.uuidString), "path": .string(external.path)]
        let preview = try await fixture.runtime.handle(IPCRequest("previewWorktreeDeletion", params: .object(params))).decode(WorktreeDeletionPreview.self)
        #expect(preview.offersBranchDeletion(branch: "doomed", checkoutMissing: false) && !preview.deletesBranchByDefault)
        params["forceDeleteBranch"] = .bool(true)
        let result = try await fixture.runtime.handle(IPCRequest("deleteWorktree", params: .object(params)))
        #expect(result["deletedCheckout"].bool == true && !FileManager.default.fileExists(atPath: external.path))
        #expect(try await ProcessRunner.run("/usr/bin/git", ["-C", fixture.repo.path, "show-ref", "--verify", "refs/heads/doomed"]).status != 0)
    }

    @Test func deletingAWorktreeWithSubmodulesGuardsCommitsOnlyItHolds() async throws {
        let fixture = try await Fixture.make(); defer { fixture.cleanup() }
        func git(_ directory: String, _ arguments: [String]) async throws {
            let options = ["-c", "protocol.file.allow=always", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid"]
            let result = try await ProcessRunner.run("/usr/bin/git", ["-C", directory] + options + arguments)
            try #require(result.status == 0, Comment(rawValue: result.error))
        }
        let library = fixture.root.appendingPathComponent("library").path
        try FileManager.default.createDirectory(atPath: library, withIntermediateDirectories: true)
        try await git(library, ["init", "-b", "main"])
        try await git(library, ["commit", "--allow-empty", "-m", "Library"])
        try await git(fixture.repo.path, ["submodule", "add", library, "library"])
        try await git(fixture.repo.path, ["commit", "-m", "Add library"])
        let tree = try await fixture.runtime.createWorktree(fixture.request).value
        try await git(tree.path, ["submodule", "update", "--init"])
        let params: JSONValue = .object(["projectID": .string(fixture.project.id.uuidString), "folderID": .string(fixture.project.folders[0].id.uuidString), "path": .string(tree.path)])
        func preview() async throws -> WorktreeDeletionPreview {
            try await fixture.runtime.handle(IPCRequest("previewWorktreeDeletion", params: params)).decode(WorktreeDeletionPreview.self)
        }
        #expect(try await preview().submodules == [.init(path: "library", localCommits: 0)])
        // A commit made and recorded in the worktree's submodule exists nowhere else.
        let submodule = URL(fileURLWithPath: tree.path).appendingPathComponent("library").path
        try await git(submodule, ["commit", "--allow-empty", "-m", "Local"])
        try await git(tree.path, ["commit", "-am", "Bump library"])
        var current = try await preview()
        #expect(!current.hasChanges && current.requiresDiscard && current.submodules == [.init(path: "library", localCommits: 1)])
        var code: String?
        do { _ = try await fixture.runtime.handle(IPCRequest("deleteWorktree", params: params)) } catch let error as ChauffeurError { code = error.code }
        #expect(code == "submodule_work" && FileManager.default.fileExists(atPath: tree.path))
        // Once the main checkout's copy holds it, a clean worktree deletes despite Git's submodule refusal.
        try await git(fixture.repo.appendingPathComponent("library").path, ["fetch", submodule, "HEAD:refs/heads/kept"])
        current = try await preview()
        #expect(!current.requiresDiscard && current.submodules == [.init(path: "library", localCommits: 0)])
        let result = try await fixture.runtime.handle(IPCRequest("deleteWorktree", params: params))
        #expect(result["deletedCheckout"].bool == true && !FileManager.default.fileExists(atPath: tree.path))
    }

    @Test func vanishedCheckoutsKeepRecordsOnlyWhileSessionsReferToThem() async throws {
        let fixture = try await Fixture.make(); defer { fixture.cleanup() }
        let folder = fixture.project.folders[0]
        let unused = try await fixture.runtime.createWorktree(fixture.request).value
        var withHistory = fixture.request; withHistory.branch = "task/history"; withHistory.retryKey = UUID()
        let remembered = try await fixture.runtime.createWorktree(withHistory).value
        let launch = LaunchRequest(projectID: fixture.project.id, groupID: fixture.project.groups[0].id, presetID: fixture.preset.id, folderID: folder.id, title: "Doomed", worktreeID: remembered.id, coordinationEnabled: false)
        await #expect(throws: ChauffeurError.self) { _ = try await fixture.runtime.launch(launch) }
        // Both directories disappear behind Chauffeur's back.
        try FileManager.default.removeItem(atPath: unused.path)
        try FileManager.default.removeItem(atPath: remembered.path)
        _ = try await fixture.runtime.handle(IPCRequest("refreshWorktrees"))
        let snapshot = await fixture.runtime.store.reload()
        #expect(snapshot.worktrees.map(\.value.id) == [remembered.id])
        #expect(snapshot.worktrees.first?.value.availability == .missing)
        // Git still lists both as prunable until an explicit prune.
        let stale = try await fixture.runtime.worktrees.inventory(at: fixture.repo.path).filter { $0.prunable }
        #expect(stale.count == 2)
        _ = try await fixture.runtime.handle(IPCRequest("pruneWorktrees", params: .object(["projectID": .string(fixture.project.id.uuidString), "folderID": .string(folder.id.uuidString)])))
        #expect(try await fixture.runtime.worktrees.inventory(at: fixture.repo.path).count == 1)
        // The remembered checkout is gone from Git too, but its history keeps the record.
        let afterPrune = await fixture.runtime.store.reload()
        #expect(afterPrune.worktrees.map(\.value.id) == [remembered.id] && afterPrune.sessions.count == 1)
        // Deleting the finished worktree removes the history and the record.
        let result = try await fixture.runtime.handle(IPCRequest("deleteWorktree", params: .object(["projectID": .string(fixture.project.id.uuidString), "folderID": .string(folder.id.uuidString), "path": .string(remembered.path)])))
        #expect(result["deletedCheckout"].bool == false && result["deletedSessions"].int == 1)
        let final = await fixture.runtime.store.reload()
        #expect(final.worktrees.isEmpty && final.sessions.isEmpty)
    }
}

private struct Fixture {
    let root: URL
    let runtime: RuntimeCoordinator
    let project: Project
    let preset: AgentPreset
    let request: WorktreeCreationRequest
    var repo: URL { root.appendingPathComponent("repo 日本語") }
    static func make(setupScript: String? = nil) async throws -> Self {
        let root = URL(fileURLWithPath: "/tmp/chauffeur-create-\(UUID())").resolvingSymlinksInPath()
        let repo = root.appendingPathComponent("repo 日本語")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "core.hooksPath", "/dev/null"], ["config", "commit.gpgsign", "false"], ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m", "Initial"]] {
            let result = try await ProcessRunner.run("/usr/bin/git", ["-C", repo.path] + args)
            guard result.status == 0 else { throw ChauffeurError("fixture_git", result.error) }
        }
        let runtime = try RuntimeCoordinator(root: root, ctlPath: "/bin/false", environment: ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "HOME": root.path])
        let set = PresetSet(name: "Worktree fixture")
        let preset = AgentPreset(setID: set.id, name: "Unavailable agent", kind: .claude, executable: root.appendingPathComponent("missing-cli").path, configurationDirectory: root.path)
        var project = Project(name: "Worktree fixture", presetSetID: set.id)
        var folder = ProjectFolder(path: repo.path)
        folder.worktreeSetupScript = setupScript
        project.addFolder(folder)
        try await runtime.store.save(set); try await runtime.store.save(preset); try await runtime.store.save(project)
        try await runtime.start()
        return Self(root: root, runtime: runtime, project: project, preset: preset, request: WorktreeCreationRequest(projectID: project.id, folderID: project.folders[0].id, branch: "task/fixture", baseRef: "HEAD"))
    }
    func reopen() throws -> RuntimeCoordinator {
        try RuntimeCoordinator(root: root, ctlPath: "/bin/false", environment: ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "HOME": root.path])
    }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
}
