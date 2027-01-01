import Foundation
import ChauffeurCore
import ChauffeurRemoteProtocol

/// Reads a checkout's commits and diffs for review, following changed submodules into
/// their own repositories. It takes no locks and changes no files, refs or index. Git
/// still runs checkout filters to compare files on disk, as its own `status` does, and
/// those can keep files of their own (`git-lfs` caches the objects it hashes).
struct WorktreeChangesReader: Sendable {
    static let branchCommitLimit = 500, fileLimit = 2000, submoduleCommitLimit = 100, submoduleDepth = 5, olderCommitLimit = 5000, unpushedLimit = 5000
    static let patchBytes = 1024 * 1024, listBytes = 32 * 1024 * 1024, countedFileBytes = 1024 * 1024, countedBytes = 32 * 1024 * 1024
    private static let commitFormat = ["%H", "%T", "%P", "%an", "%ae", "%at", "%cn", "%ce", "%ct", "%D", "%s"]
    /// Includes checkout filters such as `git-lfs`, which comparing files on disk can run.
    let searchPath: String

    init(searchPath: String = "/usr/bin:/bin") { self.searchPath = searchPath }

    // MARK: Git

    private func run(_ directory: String, _ arguments: [String], outputLimit: Int = 4 * 1024 * 1024) async throws -> CommandResult {
        try Task.checkCancellation()
        // Neither `status` nor `diff` may rewrite the index under a working agent; `diff` ignores the optional locks setting.
        return try await ProcessRunner.run("/usr/bin/git", ["-C", directory, "--literal-pathspecs", "-c", "diff.autoRefreshIndex=false"] + arguments, environment: [
            "PATH": searchPath, "HOME": FileManager.default.homeDirectoryForCurrentUser.path, "LC_ALL": "en_US.UTF-8",
            "GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0", "GIT_NO_LAZY_FETCH": "1"
        ], timeout: 30, outputLimit: outputLimit)
    }
    private func git(_ directory: String, _ arguments: [String], outputLimit: Int = 4 * 1024 * 1024) async throws -> String {
        let result = try await run(directory, arguments, outputLimit: outputLimit)
        guard result.status == 0 else {
            throw ChauffeurError("git_failed", String(result.error.prefix(2000)).trimmingCharacters(in: .whitespacesAndNewlines), path: directory)
        }
        guard !result.outputTruncated else { throw ChauffeurError("git_failed", "Git returned too much data", path: directory) }
        return result.output
    }
    private func line(_ directory: String, _ arguments: [String]) async -> String? {
        guard let output = try? await git(directory, arguments) else { return nil }
        let line = output.trimmingCharacters(in: .newlines)
        return line.isEmpty ? nil : line
    }
    private func commit(_ directory: String, _ revision: String) async -> String? {
        await line(directory, ["rev-parse", "--verify", "--quiet", "--end-of-options", revision + "^{commit}"])
    }
    private static func fields(_ output: String) -> [String] {
        var fields = output.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        if fields.last?.isEmpty == true { fields.removeLast() }
        return fields
    }

    // MARK: History

    /// `bases` are the refs the sidebar's unmerged count is measured against.
    func history(at path: String, baseBranch: String?, bases: [String], olderLimit: Int) async throws -> WorktreeHistory {
        var history = WorktreeHistory()
        _ = try await git(path, ["rev-parse", "--git-dir"])
        var status = Self.fields(try await git(path, ["status", "--porcelain=v2", "-z", "--untracked-files=all", "--find-renames", "--ignore-submodules=none"], outputLimit: Self.listBytes))[...]
        var submodules = 0, moved: [(path: String, recorded: String)] = []
        while let entry = status.popFirst() {
            history.uncommittedFiles += 1
            // The name a file was renamed from follows it.
            if entry.hasPrefix("2 ") { _ = status.popFirst() }
            // `1 XY sub mH mI mW hH hI path`: the submodule state, three modes, then the objects in HEAD and the index.
            // Split by bytes: a name starting with a combining mark would join the space before it.
            let parts = entry.utf8.split(separator: UInt8(ascii: " "), maxSplits: 8).map { String(Substring($0)) }
            guard !entry.hasPrefix("? "), parts.count == 9, parts[2].hasPrefix("S") || parts[3...5].contains("160000") else { continue }
            submodules += 1
            // Only another commit is checked out, with nothing staged or edited.
            if parts[0] == "1", parts[1] == ".M", parts[2] == "SC.." { moved.append((parts[8], parts[7])) }
        }
        history.uncommittedSubmodules = submodules
        history.onlyOutdatedSubmodules = !moved.isEmpty && moved.count == history.uncommittedFiles
        // Only wording depends on this, so a check that fails doesn't keep the commits from being listed.
        for entry in moved where history.onlyOutdatedSubmodules == true {
            let directory = try? Self.directory(path, repository: entry.path)
            let result = if let directory { try? await run(directory, ["merge-base", "--is-ancestor", "HEAD", entry.recorded]) } else { CommandResult?.none }
            try Task.checkCancellation()
            history.onlyOutdatedSubmodules = result?.status == 0
        }
        guard let head = await commit(path, "HEAD") else { return history }
        history.head = head
        let limit = max(1, min(olderLimit, Self.olderCommitLimit))
        var olderTip: String? = head
        if let baseBranch, !bases.isEmpty {
            history.baseBranch = baseBranch
            let range = [head] + bases.map { "^" + $0 }
            history.branchCommits = try await commits(path, range, limit: Self.branchCommitLimit)
            history.branchCommitCount = history.branchCommits.count < Self.branchCommitLimit ? history.branchCommits.count
                : await line(path, ["rev-list", "--count", "--end-of-options"] + range).flatMap(Int.init) ?? history.branchCommits.count
            history.mergeBase = await line(path, ["merge-base", "--end-of-options", head] + bases)
            olderTip = history.mergeBase
        }
        if let olderTip {
            let older = try await commits(path, [olderTip], limit: limit + 1)
            history.hasMoreOlder = older.count > limit && limit < Self.olderCommitLimit
            history.olderCommits = Array(older.prefix(limit))
        }
        if await line(path, ["for-each-ref", "--count=1", "--format=%(refname)", "refs/remotes/"]) != nil {
            let unpushed = Set(try await git(path, ["rev-list", "--max-count=\(Self.unpushedLimit)", head, "--not", "--remotes"]).split(separator: "\n").map(String.init))
            // At the limit, a commit missing from the list can still be unpushed.
            history.unpushedCount = unpushed.count < Self.unpushedLimit ? unpushed.count : nil
            history.unpushed = unpushed.intersection((history.branchCommits + history.olderCommits).map(\.sha))
        }
        return history
    }
    private func commits(_ path: String, _ revisions: [String], limit: Int) async throws -> [CommitSummary] {
        let output = try await git(path, ["log", "-z", "--no-show-signature", "--no-color", "--topo-order", "--decorate=full", "--encoding=UTF-8", "--max-count=\(limit)",
                                          "--format=" + Self.commitFormat.joined(separator: "%x00"), "--end-of-options"] + revisions + ["--"])
        let values = Self.fields(output), width = Self.commitFormat.count
        return stride(from: 0, to: values.count - values.count % width, by: width).map { Self.summary(Array(values[$0..<$0 + width])) }
    }
    private static func summary(_ values: [String]) -> CommitSummary {
        func date(_ value: String) -> Date { Date(timeIntervalSince1970: Double(value) ?? 0) }
        return CommitSummary(sha: values[0], tree: values[1], parents: values[2].split(separator: " ").map(String.init), author: values[3], authorEmail: values[4], authorDate: date(values[5]),
                             committer: values[6], committerEmail: values[7], committerDate: date(values[8]), refs: CommitSummary.refs(decoration: values[9]), subject: values[10])
    }

    // MARK: Changesets

    func changeset(at path: String, source: ChangesetSource) async throws -> Changeset {
        var result = Changeset(), files: [ChangedFile]
        switch source {
        case .commit(let sha, let repository):
            try Self.requireObjectName(sha)
            let directory = try Self.directory(path, repository: repository)
            guard let summary = try await commits(directory, [sha], limit: 1).first else { throw ChauffeurError("missing_commit", "That commit is no longer available", path: directory) }
            result.commit = summary
            // `%b` drops the subject even when it spans several lines.
            let body = try await git(directory, ["show", "-s", "--no-show-signature", "--no-color", "--encoding=UTF-8", "--format=%b", "--end-of-options", summary.sha, "--"])
            result.body = body.trimmingCharacters(in: .newlines)
            // A merge is compared with the branch it was made on.
            files = try await changes(root: path, repository: repository, from: summary.parents.first, to: summary.sha, depth: 0)
        case .branch(let mergeBase, let head):
            try Self.requireObjectName(mergeBase); try Self.requireObjectName(head)
            files = try await changes(root: path, repository: nil, from: mergeBase, to: head, depth: 0)
        case .uncommitted:
            files = try await changes(root: path, repository: nil, from: await commit(path, "HEAD"), to: nil, depth: 0)
        }
        result.omittedFiles = max(0, files.count - Self.fileLimit)
        result.files = Array(files.prefix(Self.fileLimit))
        return result
    }

    private func comparison(_ directory: String, from: String?, to: String?) async throws -> [String] {
        var base = from
        // The empty tree's name depends on the repository's hash function.
        if base == nil { base = await line(directory, ["hash-object", "-t", "tree", "--stdin"]) }
        guard let base else { throw ChauffeurError("git_failed", "Git could not compare with an empty tree", path: directory) }
        // The user's diff settings and drivers must not change what is parsed here.
        return ["--no-color", "--no-ext-diff", "--no-textconv", "--no-relative", "--ignore-submodules=none", "--submodule=short", "--find-renames", "--end-of-options", base] + (to.map { [$0] } ?? [])
    }

    private func changes(root: String, repository: String?, from: String?, to: String?, depth: Int) async throws -> [ChangedFile] {
        let directory = try Self.directory(root, repository: repository)
        let prefix = repository.map { $0 + "/" } ?? ""
        var files = try await listed(directory, repository: repository, from: from, to: to, staged: false)
        if to == nil {
            // Compared with a commit, a conflicted file only reads as modified, or as unchanged.
            for name in Self.fields(try await git(directory, ["diff", "--name-only", "--diff-filter=U", "--no-relative", "--no-ext-diff", "-z", "--"])) {
                if let index = files.firstIndex(where: { $0.path == prefix + name }) { files[index].status = .conflicted; continue }
                var file = ChangedFile(path: prefix + name, status: .conflicted)
                file.repository = repository; file.from = from
                files.append(file)
            }
            // Work that is staged and then undone on disk is still waiting to be committed.
            let known = Set(files.map(\.path))
            files += try await listed(directory, repository: repository, from: from, to: nil, staged: true).filter { !known.contains($0.path) }
            var budget = Self.countedBytes
            for name in Self.fields(try await git(directory, ["ls-files", "--others", "--exclude-standard", "-z"], outputLimit: Self.listBytes)) {
                var file = ChangedFile(path: prefix + name, status: .added)
                file.untracked = true; file.repository = repository
                file.additions = files.count < Self.fileLimit ? Self.lineCount(directory + "/" + name, budget: &budget) : nil
                file.deletions = file.additions.map { _ in 0 }
                files.append(file)
            }
            for index in files.indices.prefix(Self.fileLimit) where files[index].submodule == nil && !files[index].staged {
                files[index].stamp = Self.stamp(root + "/" + files[index].path)
            }
        }
        files.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        var result: [ChangedFile] = []
        for var file in files {
            guard file.submodule != nil else { result.append(file); continue }
            let inner = try await expand(&file, root: root, onDisk: to == nil && !file.staged, depth: depth)
            result.append(file); result += inner
        }
        return result
    }

    /// The entries of one comparison. `staged` compares with the index instead of the files on disk.
    private func listed(_ directory: String, repository: String?, from: String?, to: String?, staged: Bool) async throws -> [ChangedFile] {
        let prefix = repository.map { $0 + "/" } ?? ""
        let output = try await git(directory, ["diff", "--raw", "--numstat", "-z", "--no-abbrev"] + (staged ? ["--cached"] : []) + comparison(directory, from: from, to: to) + ["--"], outputLimit: Self.listBytes)
        var files: [ChangedFile] = [], order: [String: Int] = [:]
        // Files written without changing are listed too, but have no counts.
        var unchanged: Set<String> = []
        var values = Self.fields(output)[...]
        while let value = values.popFirst() {
            if value.hasPrefix(":") {
                let parts = value.dropFirst().split(separator: " ")
                guard parts.count == 5, let first = values.popFirst() else { break }
                let renamed = parts[4].hasPrefix("R") || parts[4].hasPrefix("C")
                guard let name = renamed ? values.popFirst() : first else { break }
                var file = ChangedFile(path: prefix + name, status: Self.status(parts[4]))
                file.oldPath = renamed ? prefix + first : nil
                file.repository = repository; file.from = from; file.to = to; file.staged = staged
                if staged { file.stamp = String(parts[3]) }
                if parts[0] == "160000" || parts[1] == "160000" {
                    func object(_ mode: Substring, _ sha: Substring) -> String? { mode == "160000" && sha.contains { $0 != "0" } ? String(sha) : nil }
                    file.submodule = SubmoduleChange(from: object(parts[0], parts[2]), to: object(parts[1], parts[3]))
                }
                else if to == nil, !staged, file.status == .modified, parts[0] == parts[1] { unchanged.insert(file.path) }
                if order[file.path] == nil { order[file.path] = files.count; files.append(file) }
            } else {
                let parts = value.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
                guard parts.count == 3 else { continue }
                var name = String(parts[2])
                if name.isEmpty { _ = values.popFirst(); name = values.popFirst() ?? "" }
                unchanged.remove(prefix + name)
                if let index = order[prefix + name], files[index].submodule == nil {
                    files[index].additions = Int(parts[0]); files[index].deletions = Int(parts[1])
                }
            }
        }
        return files.filter { !unchanged.contains($0.path) }
    }

    /// Fills in a changed submodule's commits and returns the files that changed inside it.
    private func expand(_ file: inout ChangedFile, root: String, onDisk: Bool, depth: Int) async throws -> [ChangedFile] {
        guard var change = file.submodule else { return [] }
        defer { file.submodule = change }
        guard file.status != .deleted else { return [] }
        guard depth < Self.submoduleDepth, let directory = try? Self.directory(root, repository: file.path) else {
            change.unavailable = "This submodule isn’t checked out here, so its changes can’t be shown."
            return []
        }
        if onDisk {
            change.to = await commit(directory, "HEAD")
            change.hasUncommittedChanges = try await !git(directory, ["status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignore-submodules=none"]).isEmpty
        }
        for sha in [change.from, change.to].compactMap({ $0 }) where await commit(directory, sha) == nil {
            change.unavailable = "Commit \(sha.prefix(8)) isn’t in this checkout’s copy of the submodule. Update the submodule to see its changes."
            return []
        }
        // A new submodule's whole contents are not this changeset's work, except what is still uncommitted.
        guard let from = change.from else {
            guard onDisk, change.hasUncommittedChanges else { return [] }
            return try await changes(root: root, repository: file.path, from: change.to, to: nil, depth: depth + 1)
        }
        if let to = change.to, from != to {
            let output = try await git(directory, ["log", "-z", "--no-show-signature", "--no-color", "--topo-order", "--encoding=UTF-8", "--max-count=\(Self.submoduleCommitLimit)",
                                                   "--format=%H%x00%an%x00%at%x00%s", "--end-of-options", "\(from)..\(to)", "--"])
            let values = Self.fields(output)
            // Only a detail of the list, so the changes are still shown when it can't be read.
            var unpushed: Set<String>?, isCapped = false
            if await line(directory, ["for-each-ref", "--count=1", "--format=%(refname)", "refs/remotes/"]) != nil {
                unpushed = (try? await git(directory, ["rev-list", "--max-count=\(Self.unpushedLimit)", to, "--not", from, "--remotes"])).map { Set($0.split(separator: "\n").map(String.init)) }
                isCapped = (unpushed?.count ?? 0) >= Self.unpushedLimit
                try Task.checkCancellation()
            }
            func isUnpushed(_ sha: String) -> Bool? {
                guard let unpushed else { return nil }
                return unpushed.contains(sha) ? true : isCapped ? nil : false
            }
            change.commits = stride(from: 0, to: values.count - values.count % 4, by: 4).map { index in
                .init(sha: values[index], author: values[index + 1], subject: values[index + 3], date: Double(values[index + 2]).map { Date(timeIntervalSince1970: $0) },
                      unpushed: isUnpushed(values[index]))
            }
            change.commitCount = change.commits.count < Self.submoduleCommitLimit ? change.commits.count
                : await line(directory, ["rev-list", "--count", "--end-of-options", "\(from)..\(to)"]).flatMap(Int.init) ?? change.commits.count
            change.droppedCommits = await line(directory, ["rev-list", "--count", "--end-of-options", "\(to)..\(from)"]).flatMap(Int.init) ?? 0
            if onDisk {
                // A move that is staged was made on purpose.
                let parent = try Self.directory(root, repository: file.repository), name = file.path.dropFirst(file.repository.map { $0.count + 1 } ?? 0)
                let recorded = await line(parent, ["rev-parse", "--verify", "--quiet", ":0:\(name)"])
                change.isOutdated = recorded == from && change.commits.isEmpty && change.droppedCommits > 0
            }
        }
        return try await changes(root: root, repository: file.path, from: from, to: onDisk ? nil : change.to, depth: depth + 1)
    }

    // MARK: Patches

    func patch(at root: String, file: ChangedFile) async throws -> FilePatch {
        let directory = try Self.directory(root, repository: file.repository)
        for sha in [file.from, file.to].compactMap({ $0 }) { try Self.requireObjectName(sha) }
        let prefix = file.repository.map { $0 + "/" } ?? ""
        let paths = try [file.oldPath, file.path].compactMap { $0 }.map { path in
            guard path.hasPrefix(prefix), Self.isInside(file.untracked && path.hasSuffix("/") ? String(path.dropLast()) : path) else { throw ChauffeurError("invalid_path", "That file is outside the checkout", path: path) }
            return String(path.dropFirst(prefix.count))
        }
        let result: CommandResult
        if file.untracked {
            guard let path = paths.last, !path.hasSuffix("/") else { return FilePatch(text: "", truncated: false) }
            // Read from disk by name, so a linked folder on the way could lead anywhere.
            guard Paths.canonical(((directory + "/" + path) as NSString).deletingLastPathComponent) == Paths.canonical(directory) + ((path as NSString).deletingLastPathComponent.isEmpty ? "" : "/" + (path as NSString).deletingLastPathComponent) else {
                throw ChauffeurError("invalid_path", "That file is outside the checkout", path: path)
            }
            // The caller says it is untracked; an ignored file must not be read on its word.
            guard try await !git(directory, ["ls-files", "--others", "--exclude-standard", "-z", "--", path]).isEmpty else {
                throw ChauffeurError("missing_change", "This file is no longer untracked", path: path)
            }
            // Exits with 1 when the files differ, which they always do unless the file is empty.
            result = try await run(directory, ["diff", "--no-index", "--no-color", "--no-ext-diff", "--no-textconv", "--unified=3", "--", "/dev/null", "./" + path], outputLimit: Self.patchBytes)
            guard result.status <= 1 || result.outputTruncated else { throw Self.failure(result, directory) }
        } else {
            // A path also matches what is below it when a file and a folder trade places.
            let only = file.status == .added ? ["--diff-filter=A"] : file.status == .deleted ? ["--diff-filter=D"] : []
            result = try await run(directory, ["diff", "--patch", "--unified=3"] + only + (file.staged ? ["--cached"] : []) + comparison(directory, from: file.from, to: file.to) + ["--"] + paths, outputLimit: Self.patchBytes)
            guard result.status == 0 || result.outputTruncated else { throw Self.failure(result, directory) }
        }
        return FilePatch(text: result.output, truncated: result.outputTruncated)
    }

    // MARK: Helpers

    private static func failure(_ result: CommandResult, _ path: String) -> ChauffeurError {
        ChauffeurError("git_failed", String(result.error.prefix(2000)).trimmingCharacters(in: .whitespacesAndNewlines), path: path)
    }
    private static func status(_ code: Substring) -> ChangedFile.Status {
        switch code.first {
        case "A", "C": .added
        case "D": .deleted
        case "R": .renamed
        case "T": .typeChanged
        default: .modified
        }
    }
    static func requireObjectName(_ sha: String) throws {
        try Validation.require((4...64).contains(sha.utf8.count) && sha.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }, "Choose a commit by its full hash")
    }
    private static func isInside(_ path: String) -> Bool {
        path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
    /// The checkout, or a submodule in it. An empty submodule folder has no `.git`,
    /// and Git run there would silently answer for the repository around it.
    private static func directory(_ root: String, repository: String?) throws -> String {
        guard let repository else { return root }
        let path = root + "/" + repository
        guard isInside(repository), Paths.canonical(path).hasPrefix(Paths.canonical(root) + "/"), FileManager.default.fileExists(atPath: path + "/.git") else {
            throw ChauffeurError("missing_submodule", "This submodule isn’t checked out here", path: path)
        }
        return path
    }
    private static func stamp(_ path: String) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return "\((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) \(attributes[.size] as? Int ?? 0)"
    }
    /// Lines in an untracked text file; `nil` for anything else, or a large file.
    private static func lineCount(_ path: String, budget: inout Int) -> Int? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path), attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? Int, size <= min(countedFileBytes, budget), let data = FileManager.default.contents(atPath: path) else { return nil }
        budget -= size
        guard !data.prefix(8000).contains(0) else { return nil }
        return data.reduce(0) { $0 + ($1 == 10 ? 1 : 0) } + (data.isEmpty || data.last == 10 ? 0 : 1)
    }
}
