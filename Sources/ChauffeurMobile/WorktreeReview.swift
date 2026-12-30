import Foundation
import Observation
import ChauffeurRemoteProtocol
import ChauffeurRemoteClient

/// One checkout's commits and changesets, shared by the review screens for as long as they are in the
/// navigation path. Screens refresh it while visible; the Mac sends only what changed.
@MainActor
@Observable
final class WorktreeReview {
    enum Target: Hashable, Sendable {
        case uncommitted
        case branch
        /// A commit of the checkout, or of the submodule at `repository`.
        case commit(sha: String, repository: String? = nil)
    }
    struct Entry {
        var changeset: Changeset?
        var error: String?
        fileprivate var version: String?
        /// What `changeset` was read from. The branch can have moved on since.
        fileprivate var source: ChangesetSource?
        fileprivate var request = 0
    }
    typealias Fetch = @MainActor (WorktreeChangesRequest) async throws -> WorktreeChangesReply

    let projectID: UUID
    let folderID: UUID
    let path: String
    /// The branch when the review was opened, or the folder's name without one.
    let name: String
    private(set) var history: WorktreeHistory?
    private(set) var historyError: String?
    private(set) var isLoadingOlder = false
    private var entries: [Target: Entry] = [:]
    @ObservationIgnored private let fetch: Fetch
    @ObservationIgnored private var historyVersion: String?
    @ObservationIgnored private var olderLimit = 50
    /// Requests are numbered as they start, so a slow reply never replaces a newer one.
    @ObservationIgnored private var requests = 0
    @ObservationIgnored private var historyRequest = 0

    init(projectID: UUID, folderID: UUID, path: String, name: String, fetch: @escaping Fetch) {
        self.projectID = projectID; self.folderID = folderID; self.path = path; self.name = name; self.fetch = fetch
    }

    func entry(_ target: Target) -> Entry { entries[target] ?? Entry() }

    /// Whether a submodule's commit is still to be pushed, as the changeset read last that brought it in says.
    func isUnpushed(_ sha: String, inSubmodule path: String) -> Bool {
        entries.values.sorted { $0.request > $1.request }.lazy.compactMap { entry in
            entry.changeset?.files.first { $0.path == path && $0.submodule != nil }?.submodule?.commits.first { $0.sha == sha }
        }.first?.unpushed == true
    }

    // MARK: Loading

    func refreshHistory() async {
        requests += 1
        let number = requests, known = historyVersion
        do {
            let reply = try await read(.history(olderLimit: olderLimit), known: known)
            // “Unchanged” says nothing about commits that arrived since it was asked; the next refresh settles it.
            guard !Task.isCancelled, number > historyRequest, reply.content != nil || historyVersion == known else { return }
            historyRequest = number
            historyError = nil
            guard let content = reply.content else { return }
            guard case .history(let latest) = content else { throw RemoteClientError.invalidResponse("The Mac did not return this checkout’s commits.") }
            history = latest
            historyVersion = reply.version
        } catch {
            guard !Task.isCancelled, number > historyRequest else { return }
            historyError = Self.message(error)
        }
    }

    func showOlder() async {
        guard !isLoadingOlder, history?.hasMoreOlder == true else { return }
        isLoadingOlder = true
        defer { isLoadingOlder = false }
        olderLimit = min(olderLimit + 100, WorktreeChangesRequest.maxOlderCommits)
        await refreshHistory()
    }

    var canShowOlder: Bool { history?.hasMoreOlder == true && olderLimit < WorktreeChangesRequest.maxOlderCommits }

    /// Reads a changeset the first time, and again when it can have changed or `force` asks for it.
    func refresh(_ target: Target, force: Bool = false) async {
        var isRead = false
        // The branch is compared from commits the history names; the rest can be read at once.
        if entry(target).changeset == nil, source(target) != nil {
            await load(target)
            isRead = true
            guard !Task.isCancelled else { return }
        }
        await refreshHistory()
        guard !Task.isCancelled else { return }
        guard let source = source(target) else {
            // Without commits of its own the branch has nothing to compare.
            if target == .branch {
                if history != nil { entries[target] = Entry(changeset: Changeset(), request: requests) }
                else { entries[target, default: Entry()].error = historyError }
            }
            return
        }
        let current = entry(target)
        // A commit never changes, but a submodule it needs can be checked out, updated or pushed later.
        let canChange = target == .uncommitted || current.changeset == nil || current.error != nil || current.source != source
            || current.changeset?.files.contains { $0.submodule?.unavailable != nil || $0.submodule?.commits.contains { $0.unpushed == true } == true } == true
        if force || (canChange && !(isRead && current.source == source)) { await load(target) }
    }

    private func source(_ target: Target) -> ChangesetSource? {
        switch target {
        case .uncommitted: return .uncommitted
        case .branch:
            guard let history, let base = history.mergeBase, let head = history.head, !history.branchCommits.isEmpty else { return nil }
            return .branch(mergeBase: base, head: head)
        case .commit(let sha, let repository): return .commit(sha: sha, repository: repository)
        }
    }

    private func load(_ target: Target) async {
        guard let source = source(target) else { return }
        requests += 1
        let number = requests, known = entry(target).version
        do {
            let reply = try await read(.changeset(source), known: known)
            guard !Task.isCancelled, number > entry(target).request, reply.content != nil || entry(target).version == known else { return }
            var latest = entry(target)
            latest.request = number
            latest.error = nil
            if let content = reply.content {
                guard case .changeset(let changeset) = content else { throw RemoteClientError.invalidResponse("The Mac did not return these changes.") }
                latest.changeset = changeset
                latest.version = reply.version
            }
            latest.source = source
            entries[target] = latest
        } catch {
            guard !Task.isCancelled, number > entry(target).request else { return }
            entries[target, default: Entry()].error = Self.message(error)
        }
    }

    func diff(of file: ChangedFile) async throws -> ParsedDiff {
        guard case .patch(let patch) = try await read(.patch(file), known: nil).content else {
            throw RemoteClientError.invalidResponse("The Mac did not return this file’s diff.")
        }
        try Task.checkCancellation()
        return await Task.detached { ParsedDiff(patch) }.value
    }

    private func read(_ query: WorktreeChangesRequest.Query, known: String?) async throws -> WorktreeChangesReply {
        try await fetch(WorktreeChangesRequest(projectID: projectID, folderID: folderID, path: path, query: query, knownVersion: known))
    }

    static func message(_ error: any Error) -> String {
        if case .remote(let remote) = error as? RemoteClientError, remote.code == "missing_worktree" {
            return "The Mac doesn’t list this checkout. If Chauffeur just started there, it appears once its first scan finishes."
        }
        return (error as? RemoteClientError)?.userMessage ?? error.localizedDescription
    }
}

/// Reviews are told apart by identity: a route holds the one its screens share.
extension WorktreeReview: Hashable {
    nonisolated static func == (left: WorktreeReview, right: WorktreeReview) -> Bool { left === right }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// A changeset's files as the phone lists them: each changed submodule with its own commits and
/// files, then the files of the repository itself.
struct ChangesetSection: Identifiable, Equatable {
    /// The submodule's entry; `nil` for the repository's own files.
    var submodule: ChangedFile?
    var files: [ChangedFile] = []
    var id: String { submodule?.id ?? "" }

    static func sections(_ changeset: Changeset) -> [ChangesetSection] {
        var submodules = changeset.files.filter { $0.submodule != nil }.map { ChangesetSection(submodule: $0) }
        let index = Dictionary(submodules.indices.map { (submodules[$0].submodule?.path ?? "", $0) }, uniquingKeysWith: { first, _ in first })
        var own = ChangesetSection()
        for file in changeset.files where file.submodule == nil {
            // A commit opened inside a submodule lists files there without an entry for the submodule.
            if let position = file.repository.flatMap({ index[$0] }) { submodules[position].files.append(file) }
            else { own.files.append(file) }
        }
        return submodules + (own.files.isEmpty ? [] : [own])
    }

    /// The files in the order they are listed, which Previous and Next follow.
    static func files(_ changeset: Changeset) -> [ChangedFile] { sections(changeset).flatMap(\.files) }
}
