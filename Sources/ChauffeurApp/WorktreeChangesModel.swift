import Foundation
import ChauffeurCore

/// What one checkout's Changes view shows: its commits, the selected changeset, and the open files' diffs.
@MainActor final class WorktreeChangesModel: ObservableObject {
    enum Selection: Hashable {
        case uncommitted, branch, commit(String)
        /// A commit made inside a changed submodule, opened from the changeset that brought it in.
        indirect case submoduleCommit(sha: String, repository: String, from: Selection)
        /// The row highlighted in the commit list.
        var listed: Selection { if case .submoduleCommit(_, _, let from) = self { from.listed } else { self } }
    }
    enum Diff: Equatable { case loaded(ParsedDiff), failed(String) }
    struct Row: Identifiable {
        enum Content {
            case file(ChangedFile), submoduleCommit(SubmoduleChange.Commit, repository: String)
            case summary(String), line(ParsedDiff.Line), message(String), loading(ChangedFile)
        }
        let id: String
        let content: Content
    }
    typealias Call = @MainActor (_ method: String, _ params: JSONValue) async throws -> JSONValue

    let projectID: UUID, folderID: UUID, path: String
    @Published private(set) var history: WorktreeHistory?
    @Published private(set) var historyError: String?
    @Published private(set) var selection: Selection?
    @Published private(set) var changeset: Changeset?
    @Published private(set) var changesetError: String?
    /// The changeset's files with their open diffs, flattened so only visible lines are drawn.
    @Published private(set) var rows: [Row] = []
    @Published private(set) var expanded: Set<String> = []
    @Published var focusedFile: String?
    private var diffs: [String: Diff] = [:]
    private var loading: Set<String> = []
    private var waiting: [ChangedFile] = []
    private static let maximumLoads = 4
    private var rebuildTask: Task<Void, Never>?
    private var olderLimit = 100
    /// Replies for an earlier selection carry an earlier number and are dropped.
    private var generation = 0
    /// Requests are numbered as they start, so a slow reply never replaces a newer one.
    private var requests = 0, historyRequest = 0, changesetRequest = 0
    /// What `changeset` was read from. The branch can have moved on since.
    private var changesetSource: ChangesetSource?
    private var changesetTask: Task<Void, Never>?
    var call: Call = { _, _ in .null }

    init(projectID: UUID, folderID: UUID, path: String) { self.projectID = projectID; self.folderID = folderID; self.path = path }

    // MARK: Loading

    private func request<T: Decodable & Sendable>(_ method: String, _ extra: [String: JSONValue] = [:], as type: T.Type) async throws -> T {
        let base: [String: JSONValue] = ["projectID": .string(projectID.uuidString), "folderID": .string(folderID.uuidString), "path": .string(path)]
        let reply = try await call(method, .object(base.merging(extra) { $1 }))
        return try await Task.detached { try reply.decode(type) }.value
    }
    /// Re-reads the commits, and the changeset when it can have changed. Keeps the selection, open files and scroll position.
    func refresh() async {
        requests += 1
        let number = requests
        do {
            let latest = try await request("worktreeHistory", ["olderLimit": .number(Double(olderLimit))], as: WorktreeHistory.self)
            guard !Task.isCancelled, number > historyRequest else { return }
            historyRequest = number
            if latest != history { history = latest }
            if historyError != nil { historyError = nil }
            guard let selection, isListed(selection.listed) else { select(defaultSelection); return }
            // A commit never changes, but a submodule it needs can be checked out or updated later.
            if selection.listed == .uncommitted || changeset == nil || changesetError != nil || source(selection) != changesetSource
                || changeset?.files.contains(where: { $0.submodule?.unavailable != nil }) == true { await reload() }
        } catch is CancellationError {} catch {
            guard !Task.isCancelled else { return }
            historyError = error.localizedDescription
        }
    }
    func loadMoreOlder() {
        guard history?.hasMoreOlder == true, olderLimit <= (history?.olderCommits.count ?? 0) else { return }
        olderLimit += 200
        Task { await refresh() }
    }
    private var defaultSelection: Selection? {
        guard let history else { return nil }
        if let commit = history.branchCommits.first { return .commit(commit.sha) }
        if history.uncommittedFiles > 0 { return .uncommitted }
        return history.olderCommits.first.map { .commit($0.sha) }
    }
    /// Selectable rows of the commit list, in order.
    var listed: [Selection] {
        guard let history else { return [] }
        return (history.uncommittedFiles > 0 ? [.uncommitted] : []) + (showsBranch ? [.branch] : [])
            + (history.branchCommits + history.olderCommits).map { .commit($0.sha) }
    }
    var showsBranch: Bool { history?.mergeBase != nil && history?.branchCommits.isEmpty == false }
    private func isListed(_ selection: Selection) -> Bool { listed.contains(selection) }

    func select(_ selection: Selection?) {
        guard selection != self.selection else { return }
        generation += 1
        self.selection = selection
        changeset = nil; changesetError = nil; changesetSource = nil; diffs = [:]; loading = []; waiting = []; expanded = []; rows = []; focusedFile = nil
        changesetTask?.cancel()
        changesetTask = Task { await reload() }
    }
    func move(_ offset: Int) {
        let listed = listed
        guard !listed.isEmpty else { return }
        let index = selection.flatMap { listed.firstIndex(of: $0.listed) } ?? -1
        select(listed[min(max(index + offset, 0), listed.count - 1)])
    }
    func retryChangeset() { Task { await reload() } }

    private func source(_ selection: Selection) -> ChangesetSource? {
        switch selection {
        case .uncommitted: .uncommitted
        case .branch: if let base = history?.mergeBase, let head = history?.head { .branch(mergeBase: base, head: head) } else { nil }
        case .commit(let sha): .commit(sha: sha, repository: nil)
        case .submoduleCommit(let sha, let repository, _): .commit(sha: sha, repository: repository)
        }
    }
    private func reload() async {
        guard let selection, let source = source(selection) else { return }
        let generation = generation
        requests += 1
        let number = requests
        do {
            let latest = try await request("worktreeChangeset", ["source": .from(source)], as: Changeset.self)
            guard generation == self.generation, !Task.isCancelled, number > changesetRequest else { return }
            changesetRequest = number; changesetSource = source
            if changesetError != nil { changesetError = nil }
            let previous = changeset
            guard latest != previous else { return }
            changeset = latest
            if previous == nil {
                let first = latest.files.first { $0.submodule == nil }
                expanded = Set(latest.files.filter { $0.submodule != nil }.map(\.id) + [first?.id].compactMap { $0 })
                focusedFile = first?.id
            } else {
                // The commits compared and the file's last write are part of its entry, so an open diff is read again only when it can differ.
                let before = Dictionary(previous?.files.map { ($0.id, $0) } ?? [], uniquingKeysWith: { $1 })
                for file in latest.files where before[file.id] != file && diffs[file.id] != nil {
                    if expanded.contains(file.id) { loadDiff(file) } else { diffs[file.id] = nil }
                }
            }
            rebuildRows()
        } catch is CancellationError {} catch {
            guard generation == self.generation, !Task.isCancelled else { return }
            changesetError = error.localizedDescription
        }
    }
    /// Reads a file's diff. An open one stays on screen until its replacement arrives.
    func loadDiff(_ file: ChangedFile) {
        guard file.submodule == nil, !loading.contains(file.id) else { return }
        guard loading.count < Self.maximumLoads else {
            waiting.removeAll { $0.id == file.id }
            waiting.append(file)
            return
        }
        loading.insert(file.id)
        let generation = generation
        Task {
            let diff: Diff
            do {
                let patch = try await request("worktreeFilePatch", ["file": .from(file)], as: FilePatch.self)
                diff = .loaded(await Task.detached { ParsedDiff(patch) }.value)
            } catch { diff = .failed(error.localizedDescription) }
            guard generation == self.generation else { return }
            loading.remove(file.id)
            if let current = changeset?.files.first(where: { $0.id == file.id }) {
                if current == file {
                    if diffs[file.id] != diff { diffs[file.id] = diff; scheduleRebuild() }
                } else if expanded.contains(file.id) {
                    // It changed while this was read, and its row is already on screen, so nothing else asks again.
                    loadDiff(current)
                }
            }
            // The newest request is for what was last scrolled into view.
            while loading.count < Self.maximumLoads, let next = waiting.popLast() {
                if let current = changeset?.files.first(where: { $0.id == next.id }), expanded.contains(current.id) { loadDiff(current) }
            }
        }
    }
    /// Diffs often arrive together; each rebuild goes through every row.
    private func scheduleRebuild() {
        guard rebuildTask == nil else { return }
        rebuildTask = Task {
            try? await Task.sleep(for: .milliseconds(30))
            rebuildTask = nil
            rebuildRows()
        }
    }

    // MARK: Files

    var allExpanded: Bool { changeset.map { !$0.files.isEmpty && $0.files.allSatisfy { expanded.contains($0.id) } } ?? false }
    func toggleAll() {
        expanded = allExpanded ? [] : Set(changeset?.files.map(\.id) ?? [])
        rebuildRows()
    }
    func toggle(_ file: ChangedFile) {
        focusedFile = file.id
        if expanded.remove(file.id) == nil { expanded.insert(file.id) }
        // A diff that failed is tried again each time the file is opened.
        if case .failed = diffs[file.id] { diffs[file.id] = nil }
        rebuildRows()
    }
    private func rebuildRows() {
        var rows: [Row] = []
        for file in changeset?.files ?? [] {
            var index = 0
            func add(_ content: Row.Content) { rows.append(Row(id: "\(file.id)\0\(index)", content: content)); index += 1 }
            add(.file(file))
            guard expanded.contains(file.id) else { continue }
            if let change = file.submodule {
                add(.summary(Self.summary(change, removed: file.status == .deleted)))
                for commit in change.commits { add(.submoduleCommit(commit, repository: file.path)) }
                if change.commitCount > change.commits.count { add(.message("\(change.commitCount - change.commits.count) older commits aren’t listed.")) }
                if let reason = change.unavailable { add(.message(reason)) }
                continue
            }
            if file.staged { add(.message("Staged, then undone on disk. This is what is staged.")) }
            switch diffs[file.id] {
            case nil: add(.loading(file))
            case .failed(let message): add(.message(message))
            case .loaded(let diff):
                add(.summary(Self.summary(diff)))
                if diff.isBinary { add(.message("Binary file. Its contents can’t be compared here.")) }
                else if diff.lines.isEmpty { add(.message(file.path.hasSuffix("/") ? "This folder is a separate Git repository." : "No lines changed.")) }
                for line in diff.lines { add(.line(line)) }
                if diff.truncated { add(.message("This diff is too large to show in full.")) }
            }
        }
        self.rows = rows
    }
    private static func summary(_ diff: ParsedDiff) -> String {
        ([count(diff.hunks, "chunk"), count(diff.additions, "insertion"), count(diff.deletions, "deletion")] + (diff.modeChange.map { ["mode \($0)"] } ?? [])).joined(separator: ", ")
    }
    private static func summary(_ change: SubmoduleChange, removed: Bool) -> String {
        func short(_ sha: String?) -> String { sha.map { String($0.prefix(8)) } ?? "none" }
        if removed { return "Submodule removed, was at \(short(change.from))" }
        var parts = [change.from == nil ? "Submodule added at \(short(change.to))" : change.from == change.to ? "Submodule at \(short(change.to))" : "Submodule \(short(change.from)) → \(short(change.to))"]
        if change.commitCount > 0 { parts.append(count(change.commitCount, "new commit")) }
        if change.droppedCommits > 0 { parts.append("\(count(change.droppedCommits, "commit")) no longer included") }
        if change.hasUncommittedChanges { parts.append("uncommitted changes") }
        return parts.joined(separator: ", ")
    }
    static func count(_ value: Int, _ noun: String) -> String { "\(value) \(noun)\(value == 1 ? "" : "s")" }
}
