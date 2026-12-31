import Foundation

// What the Changes views on the Mac and the iPhone show. The runtime reads it from Git and sends it
// to both, so these types are part of the remote protocol: a field added later must be optional.

/// One commit as the Changes view lists it.
public struct CommitSummary: Codable, Equatable, Sendable, Identifiable {
    public struct Ref: Codable, Equatable, Sendable, Hashable {
        public enum Kind: String, Codable, Sendable { case head, branch, remote, tag }
        public var kind: Kind
        public var name: String
        public init(_ kind: Kind, _ name: String) { self.kind = kind; self.name = name }
    }
    public var sha: String
    public var tree: String
    public var parents: [String]
    public var author: String
    public var authorEmail: String
    public var authorDate: Date
    public var committer: String
    public var committerEmail: String
    public var committerDate: Date
    public var refs: [Ref]
    public var subject: String
    public var id: String { sha }
    public var shortSHA: String { String(sha.prefix(8)) }
    public init(sha: String, tree: String, parents: [String], author: String, authorEmail: String, authorDate: Date,
                committer: String, committerEmail: String, committerDate: Date, refs: [Ref], subject: String) {
        self.sha = sha; self.tree = tree; self.parents = parents
        self.author = author; self.authorEmail = authorEmail; self.authorDate = authorDate
        self.committer = committer; self.committerEmail = committerEmail; self.committerDate = committerDate
        self.refs = refs; self.subject = subject
    }
    /// Up to two letters standing in for the author's picture.
    public static func initials(_ name: String) -> String {
        let words = name.split(whereSeparator: \.isWhitespace)
        let letters = [words.first, words.count > 1 ? words.last : nil].compactMap { $0?.first { $0.isLetter || $0.isNumber } }
        return String(letters).uppercased()
    }
    /// Parses `%D` printed with `--decorate=full`. Ref names cannot contain spaces.
    public static func refs(decoration: String) -> [Ref] {
        var result: [Ref] = []
        func add(_ name: Substring) {
            if name.hasPrefix("refs/heads/") { result.append(Ref(.branch, String(name.dropFirst(11)))) }
            else if name.hasPrefix("refs/remotes/"), !name.hasSuffix("/HEAD") { result.append(Ref(.remote, String(name.dropFirst(13)))) }
        }
        for item in decoration.components(separatedBy: ", ") where !item.isEmpty {
            if item == "HEAD" { result.append(Ref(.head, "HEAD")) }
            else if item.hasPrefix("HEAD -> ") { result.append(Ref(.head, "HEAD")); add(item.dropFirst(8)) }
            else if item.hasPrefix("tag: refs/tags/") { result.append(Ref(.tag, String(item.dropFirst(15)))) }
            else { add(item[...]) }
        }
        return result
    }
}

/// A checkout's commits, split at the branch it is measured against.
public struct WorktreeHistory: Codable, Equatable, Sendable {
    /// `nil` in a repository without commits.
    public var head: String?
    /// The branch the worktree started from; `nil` for the main checkout.
    public var baseBranch: String?
    /// Where the branch left its base, which the whole-branch diff starts from.
    public var mergeBase: String?
    /// Commits the base lacks, newest first; the same ones the sidebar counts.
    public var branchCommits: [CommitSummary] = []
    public var branchCommitCount = 0
    /// Commits already in the base, or all of them when there is no base.
    public var olderCommits: [CommitSummary] = []
    public var hasMoreOlder = false
    /// Set when commits were left out to fit a reply to a phone, so asking for more would not list them.
    public var isCut: Bool?
    /// Listed commits no remote branch holds; empty when there are no remote branches.
    public var unpushed: Set<String> = []
    /// Files with changes to commit; a changed submodule counts once.
    public var uncommittedFiles = 0
    public init() {}
}

/// What a changeset shows.
public enum ChangesetSource: Codable, Hashable, Sendable {
    /// A commit of the checkout, or of the submodule at `repository`.
    case commit(sha: String, repository: String?)
    /// Everything since `mergeBase`, up to and including `head`.
    case branch(mergeBase: String, head: String)
    /// Staged, unstaged and untracked work.
    case uncommitted
}

public struct ChangedFile: Codable, Equatable, Hashable, Sendable, Identifiable {
    public enum Status: String, Codable, Sendable { case added, modified, deleted, renamed, conflicted, typeChanged }
    /// Path in the checkout, including the submodule it is in.
    public var path: String
    public var oldPath: String?
    public var status: Status
    /// `nil` for binary files and those too large to count.
    public var additions: Int?
    public var deletions: Int?
    public var untracked = false
    /// Staged, but undone again on disk, so it shows what is staged.
    public var staged = false
    /// Changes whenever the file on disk is written, or what is staged of it, even when its counts stay the same.
    public var stamp: String?
    /// The submodule holding the file, relative to the checkout.
    public var repository: String?
    /// The commits compared, in that repository: no `from` means an empty tree, no `to` the files on disk.
    public var from: String?
    public var to: String?
    /// Set when the entry is a submodule rather than a file.
    public var submodule: SubmoduleChange?
    /// A path can be listed twice: removed from Git, and still on disk as an untracked file.
    /// The marker goes first: Swift 6.2.4 miscompiles appending a short literal that starts with NUL in optimized builds, which crashed.
    public var id: String { untracked ? "untracked\0" + path : path }
    public init(path: String, status: Status) { self.path = path; self.status = status }
}

/// How a submodule moved. Its changed files follow it in the changeset.
public struct SubmoduleChange: Codable, Equatable, Hashable, Sendable {
    public struct Commit: Codable, Equatable, Hashable, Sendable, Identifiable {
        public var sha: String
        public var author: String
        public var subject: String
        public var date: Date?
        /// Whether no remote branch of the submodule holds it; `nil` when it has no remote branches.
        public var unpushed: Bool?
        public var id: String { sha }
        public init(sha: String, author: String, subject: String, date: Date? = nil, unpushed: Bool? = nil) {
            self.sha = sha; self.author = author; self.subject = subject; self.date = date; self.unpushed = unpushed
        }
    }
    public var from: String?
    public var to: String?
    /// Commits it gained, newest first, and how many there are when only some are listed.
    public var commits: [Commit] = []
    public var commitCount = 0
    /// Commits the new version no longer has, as after a reset or a switch of branches.
    public var droppedCommits = 0
    /// Whether the submodule has work its own repository has not committed.
    public var hasUncommittedChanges = false
    /// Why its files are not listed.
    public var unavailable: String?
    public init(from: String?, to: String?) { self.from = from; self.to = to }
}

public struct Changeset: Codable, Equatable, Sendable {
    public var commit: CommitSummary?
    /// The commit message after its subject.
    public var body: String?
    public var files: [ChangedFile] = []
    /// Files left out because the changeset is too large.
    public var omittedFiles = 0
    public init() {}
    public var additions: Int { files.reduce(0) { $0 + ($1.additions ?? 0) } }
    public var deletions: Int { files.reduce(0) { $0 + ($1.deletions ?? 0) } }
}

/// One file's patch as Git printed it. Clients parse it, which keeps replies small.
public struct FilePatch: Codable, Equatable, Sendable {
    public var text: String
    public var truncated: Bool
    public init(text: String, truncated: Bool) { self.text = text; self.truncated = truncated }
}

public struct ParsedDiff: Equatable, Sendable {
    public enum LineKind: Equatable, Sendable { case hunk, context, addition, deletion, note }
    public struct Line: Equatable, Sendable {
        public var kind: LineKind
        public var old: Int?
        public var new: Int?
        public var text: String
    }
    public var lines: [Line] = []
    public var hunks = 0
    public var additions = 0
    public var deletions = 0
    public var isBinary = false
    public var truncated = false
    /// File mode changes, such as a script becoming executable.
    public var modeChange: String?

    static let maximumLines = 5000, maximumLineLength = 2000

    public init(_ patch: FilePatch) {
        truncated = patch.truncated
        var old = 0, new = 0, oldLeft = 0, newLeft = 0
        var oldMode: String?
        var raw = patch.text.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        if raw.last?.isEmpty == true { raw.removeLast() }
        // A cut-off patch can end inside a line.
        else if truncated { _ = raw.popLast() }
        for bytes in raw {
            if lines.count >= Self.maximumLines { truncated = true; break }
            let marker = bytes.first
            // Counting against the hunk header tells content such as `--- x` from a file header.
            if oldLeft > 0 || newLeft > 0 {
                switch marker {
                case UInt8(ascii: "+"):
                    lines.append(Line(kind: .addition, old: nil, new: new, text: Self.text(bytes.dropFirst()))); new += 1; newLeft -= 1; additions += 1; continue
                case UInt8(ascii: "-"):
                    lines.append(Line(kind: .deletion, old: old, new: nil, text: Self.text(bytes.dropFirst()))); old += 1; oldLeft -= 1; deletions += 1; continue
                case UInt8(ascii: " "), nil:
                    lines.append(Line(kind: .context, old: old, new: new, text: Self.text(bytes.dropFirst()))); old += 1; new += 1; oldLeft -= 1; newLeft -= 1; continue
                case UInt8(ascii: "\\"): break
                default: oldLeft = 0; newLeft = 0
                }
            }
            let line = Self.text(bytes)
            if marker == UInt8(ascii: "\\") {
                lines.append(Line(kind: .note, old: nil, new: nil, text: String(line.dropFirst(2))))
            } else if line.hasPrefix("@@ -"), let header = Self.header(line) {
                (old, oldLeft, new, newLeft) = header
                hunks += 1
                lines.append(Line(kind: .hunk, old: nil, new: nil, text: line))
            } else if line.hasPrefix("Binary files ") {
                isBinary = true
            } else if line.hasPrefix("old mode ") {
                oldMode = String(line.dropFirst(9))
            } else if line.hasPrefix("new mode "), let oldMode {
                modeChange = "\(oldMode) → \(line.dropFirst(9))"
            }
        }
    }
    private static func text(_ bytes: some Sequence<UInt8>) -> String {
        var data = Array(bytes.prefix(maximumLineLength * 4))
        if data.last == UInt8(ascii: "\r") { data.removeLast() }
        let text = String(decoding: data, as: UTF8.self)
        return text.count > maximumLineLength ? text.prefix(maximumLineLength) + "…" : text
    }
    /// `@@ -old,count +new,count @@`; a missing count means one line.
    private static func header(_ line: String) -> (Int, Int, Int, Int)? {
        let parts = line.split(separator: " ")
        guard parts.count >= 4, parts[1].hasPrefix("-"), parts[2].hasPrefix("+") else { return nil }
        func range(_ part: Substring) -> (Int, Int)? {
            let numbers = part.dropFirst().split(separator: ",").map { Int($0) }
            guard let start = numbers.first ?? nil else { return nil }
            return (start, numbers.count > 1 ? numbers[1] ?? 0 : 1)
        }
        guard let old = range(parts[1]), let new = range(parts[2]) else { return nil }
        return (old.0, old.1, new.0, new.1)
    }
}

public enum ChangesText {
    public static func count(_ value: Int, _ noun: String) -> String { "\(value) \(noun)\(value == 1 ? "" : "s")" }
}

extension ParsedDiff {
    public var summary: String {
        ([ChangesText.count(hunks, "chunk"), ChangesText.count(additions, "insertion"), ChangesText.count(deletions, "deletion")] + (modeChange.map { ["mode \($0)"] } ?? [])).joined(separator: ", ")
    }
}

extension SubmoduleChange {
    public func summary(removed: Bool) -> String {
        func short(_ sha: String?) -> String { sha.map { String($0.prefix(8)) } ?? "none" }
        if removed { return "Submodule removed, was at \(short(from))" }
        var parts = [from == nil ? "Submodule added at \(short(to))" : from == to ? "Submodule at \(short(to))" : "Submodule \(short(from)) → \(short(to))"]
        if commitCount > 0 { parts.append(ChangesText.count(commitCount, "new commit")) }
        if droppedCommits > 0 { parts.append("\(ChangesText.count(droppedCommits, "commit")) no longer included") }
        if hasUncommittedChanges { parts.append("uncommitted changes") }
        return parts.joined(separator: ", ")
    }
}
