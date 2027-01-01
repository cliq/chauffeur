import Foundation
import Testing
import ChauffeurCore
import ChauffeurRemoteProtocol
@testable import ChauffeurRuntimeKit

struct WorktreeChangesTests {
    @Test func historySplitsBranchCommitsFromTheBaseAndMarksUnpushedOnes() async throws {
        let repo = try await Repo(); defer { repo.cleanup() }
        try await repo.commit("Base", ["a.txt": "one\n"])
        try await repo.git(["update-ref", "refs/remotes/origin/main", "HEAD"])
        try await repo.git(["switch", "-c", "feature"])
        try await repo.commit("First", ["a.txt": "two\n"])
        try await repo.git(["update-ref", "refs/remotes/origin/feature", "HEAD"])
        try await repo.commit("Second", ["b.txt": "new\n"])
        try repo.write("c.txt", "loose\n")
        let history = try await repo.reader.history(at: repo.path, baseBranch: "main", bases: ["refs/heads/main", "refs/remotes/origin/main"], olderLimit: 10)
        #expect(history.branchCommits.map(\.subject) == ["Second", "First"] && history.branchCommitCount == 2)
        #expect(history.olderCommits.map(\.subject) == ["Base"] && !history.hasMoreOlder)
        #expect(history.unpushed == [history.branchCommits[0].sha] && history.unpushedCount == 1)
        #expect(history.isPushed(history.branchCommits[0].sha) == false && history.isPushed(history.branchCommits[1].sha) == true)
        #expect(history.uncommittedFiles == 1 && history.uncommittedSummary == "1 changed file")
        #expect(history.branchCommits[0].refs == [.init(.head, "HEAD"), .init(.branch, "feature")])
        #expect(history.branchCommits[1].refs == [.init(.remote, "origin/feature")])
        #expect(history.mergeBase == history.olderCommits.first?.sha)

        let plain = try await repo.reader.history(at: repo.path, baseBranch: nil, bases: [], olderLimit: 2)
        #expect(plain.branchCommits.isEmpty && plain.olderCommits.map(\.subject) == ["Second", "First"] && plain.hasMoreOlder)
    }

    @Test func repositoryWithoutCommitsShowsItsFilesAsUncommitted() async throws {
        let repo = try await Repo(); defer { repo.cleanup() }
        try repo.write("staged.txt", "one\ntwo\n"); try repo.write("loose.txt", "three")
        try await repo.git(["add", "staged.txt"])
        let history = try await repo.reader.history(at: repo.path, baseBranch: nil, bases: [], olderLimit: 10)
        #expect(history.head == nil && history.olderCommits.isEmpty && history.uncommittedFiles == 2)
        let changes = try await repo.reader.changeset(at: repo.path, source: .uncommitted)
        #expect(changes.files.map(\.path) == ["loose.txt", "staged.txt"] && changes.additions == 3)
        #expect(changes.files.map(\.untracked) == [true, false])
        for file in changes.files { #expect(try await ParsedDiff(repo.reader.patch(at: repo.path, file: file)).additions == file.additions) }
    }

    @Test func commitChangesetListsEveryKindOfChangeWithUnusualNames() async throws {
        let repo = try await Repo(); defer { repo.cleanup() }
        let long = (1...30).map { "line \($0)\n" }.joined()
        try await repo.commit("Base", ["old name.txt": long, "gone.txt": "bye\n", "édité [1].txt": "a\r\nb\r\n"])
        try await repo.git(["mv", "old name.txt", "new\tname.txt"])
        try await repo.git(["rm", "-q", "gone.txt"])
        try Data([0, 1, 2, 3]).write(to: repo.url.appendingPathComponent("blob.bin"))
        try await repo.commit("Subject line\n\nBody text\n\nTrailer: yes", ["édité [1].txt": "a\r\nc\r\n"])
        // Diff preferences and drivers from the user's configuration must not change what is read.
        for setting in [["diff.noprefix", "true"], ["diff.external", "/usr/bin/false"], ["diff.renames", "false"], ["color.ui", "always"], ["diff.context", "0"], ["log.showSignature", "true"]] { try await repo.git(["config"] + setting) }
        let sha = try await repo.head()
        let changes = try await repo.reader.changeset(at: repo.path, source: .commit(sha: sha, repository: nil))
        #expect(changes.commit?.subject == "Subject line" && changes.body == "Body text\n\nTrailer: yes")
        let files = Dictionary(uniqueKeysWithValues: changes.files.map { ($0.path, $0) })
        #expect(files.count == 4)
        #expect(files["new\tname.txt"]?.status == .renamed && files["new\tname.txt"]?.oldPath == "old name.txt" && files["new\tname.txt"]?.additions == 0)
        #expect(files["gone.txt"]?.status == .deleted && files["gone.txt"]?.deletions == 1)
        #expect(files["blob.bin"]?.status == .added && files["blob.bin"]?.additions == nil)
        #expect(try await ParsedDiff(repo.reader.patch(at: repo.path, file: #require(files["blob.bin"]))).isBinary)
        let edited = try await ParsedDiff(repo.reader.patch(at: repo.path, file: #require(files["édité [1].txt"])))
        #expect(edited.lines.map(\.text).dropFirst() == ["a", "b", "c"] && edited.lines.map(\.kind) == [.hunk, .context, .deletion, .addition])
        #expect(try await ParsedDiff(repo.reader.patch(at: repo.path, file: #require(files["new\tname.txt"]))).lines.isEmpty)
    }

    @Test func wholeBranchLeavesOutWhatTheBaseGainedAndWhatIsUncommitted() async throws {
        let repo = try await Repo(); defer { repo.cleanup() }
        try await repo.commit("Base", ["a.txt": "one\n"])
        try await repo.git(["switch", "-c", "feature"])
        try await repo.commit("First", ["b.txt": "1\n"]); try await repo.commit("Second", ["b.txt": "2\n"])
        try await repo.git(["switch", "main"]); try await repo.commit("Elsewhere", ["other.txt": "x\n"])
        try await repo.git(["switch", "feature"]); try repo.write("loose.txt", "x\n")
        let history = try await repo.reader.history(at: repo.path, baseBranch: "main", bases: ["refs/heads/main"], olderLimit: 10)
        let changes = try await repo.reader.changeset(at: repo.path, source: .branch(mergeBase: #require(history.mergeBase), head: #require(history.head)))
        #expect(changes.files.map(\.path) == ["b.txt"] && changes.additions == 1)
    }

    @Test func mergeCommitIsComparedWithTheBranchItWasMadeOn() async throws {
        let repo = try await Repo(); defer { repo.cleanup() }
        try await repo.commit("Base", ["a.txt": "one\n"])
        try await repo.git(["switch", "-c", "side"]); try await repo.commit("Side", ["side.txt": "s\n"])
        try await repo.git(["switch", "main"]); try await repo.commit("Main", ["main.txt": "m\n"])
        try await repo.git(["merge", "--no-ff", "-m", "Merge side", "side"])
        let changes = try await repo.reader.changeset(at: repo.path, source: .commit(sha: repo.head(), repository: nil))
        #expect(changes.commit?.parents.count == 2 && changes.files.map(\.path) == ["side.txt"])
    }

    @Test func conflictedFileIsListedOnceAsAConflict() async throws {
        let repo = try await Repo(); defer { repo.cleanup() }
        try await repo.commit("Base", ["a.txt": "one\n"])
        try await repo.git(["switch", "-c", "side"]); try await repo.commit("Side", ["a.txt": "side\n"])
        try await repo.git(["switch", "main"]); try await repo.commit("Main", ["a.txt": "main\n"])
        _ = try await repo.run(["merge", "side"])
        let files = try await repo.reader.changeset(at: repo.path, source: .uncommitted).files
        #expect(files.map(\.path) == ["a.txt"] && files.first?.status == .conflicted)
        #expect(try await ParsedDiff(repo.reader.patch(at: repo.path, file: #require(files.first))).additions > 0)
    }

    @Test func submoduleChangesAreFollowedInCommitsBranchesAndUncommittedWork() async throws {
        let repo = try await Repo(), library = try await Repo(); defer { repo.cleanup(); library.cleanup() }
        try await library.commit("Library base", ["lib.txt": "one\n"])
        try await repo.commit("Base", ["a.txt": "one\n"])
        try await repo.git(["-c", "protocol.file.allow=always", "submodule", "add", "-q", library.path, "libs/core"])
        try await repo.commit("Add library", [:])
        let base = try await repo.head()
        // Adding a submodule does not list everything it already contained.
        let adding = try await repo.reader.changeset(at: repo.path, source: .commit(sha: base, repository: nil))
        #expect(adding.files.map(\.path) == [".gitmodules", "libs/core"] && adding.files[1].submodule?.from == nil)

        let inside = repo.nested("libs/core")
        try await inside.commit("Library change", ["lib.txt": "two\n"])
        let libraryHead = try await inside.head()

        // The agent committed in the submodule, but the parent has not recorded it.
        var changes = try await repo.reader.changeset(at: repo.path, source: .uncommitted)
        #expect(changes.files.map(\.path) == ["libs/core", "libs/core/lib.txt"])
        #expect(changes.files[0].submodule?.commits.map(\.subject) == ["Library change"] && changes.files[0].submodule?.hasUncommittedChanges == false)
        let made = try #require(changes.files[0].submodule?.commits.first)
        #expect(made.unpushed == true && made.date.map { abs($0.timeIntervalSinceNow) < 600 } == true)

        try inside.write("draft.txt", "draft\n")
        changes = try await repo.reader.changeset(at: repo.path, source: .uncommitted)
        #expect(changes.files.map(\.path) == ["libs/core", "libs/core/draft.txt", "libs/core/lib.txt"])
        #expect(changes.files[0].submodule?.hasUncommittedChanges == true)
        for file in changes.files.dropFirst() { #expect(try await ParsedDiff(repo.reader.patch(at: repo.path, file: file)).additions == 1) }

        try await repo.commit("Update library", ["a.txt": "two\n"])
        let updated = try await repo.head()
        for source in [ChangesetSource.commit(sha: updated, repository: nil), .branch(mergeBase: base, head: updated)] {
            let files = try await repo.reader.changeset(at: repo.path, source: source).files
            #expect(files.map(\.path) == ["a.txt", "libs/core", "libs/core/lib.txt"])
            let file = try #require(files.last)
            #expect(file.repository == "libs/core" && file.additions == 1 && file.to == libraryHead)
            #expect(try await ParsedDiff(repo.reader.patch(at: repo.path, file: file)).lines.last?.text == "two")
        }
        // A submodule's own commit opens by itself, with paths from the checkout's root.
        let own = try await repo.reader.changeset(at: repo.path, source: .commit(sha: libraryHead, repository: "libs/core"))
        #expect(own.commit?.subject == "Library change" && own.files.map(\.path) == ["libs/core/lib.txt"])

        // Without the submodule checked out, the change is still listed, with the reason.
        try await repo.git(["submodule", "deinit", "-q", "-f", "libs/core"])
        let missing = try await repo.reader.changeset(at: repo.path, source: .commit(sha: updated, repository: nil))
        #expect(missing.files.map(\.path) == ["a.txt", "libs/core"] && missing.files[1].submodule?.unavailable != nil)
    }

    @Test func restagingOtherContentWithTheSameCountsChangesTheEntry() async throws {
        let repo = try await Repo(); defer { repo.cleanup() }
        try await repo.commit("Base", ["a.txt": "one\n"])
        var entries: [ChangedFile] = []
        for text in ["two\n", "six\n"] {
            try repo.write("a.txt", text); try await repo.git(["add", "a.txt"])
            try repo.write("a.txt", "one\n")
            entries.append(try #require(try await repo.reader.changeset(at: repo.path, source: .uncommitted).files.first))
        }
        #expect(entries.allSatisfy { $0.staged && $0.additions == 1 } && entries[0] != entries[1])
    }

    @Test func rewoundSubmoduleReportsTheCommitsItDropped() async throws {
        let repo = try await Repo(), library = try await Repo(); defer { repo.cleanup(); library.cleanup() }
        try await library.commit("One", ["lib.txt": "one\n"]); try await library.commit("Two", ["lib.txt": "two\n"])
        try await repo.git(["-c", "protocol.file.allow=always", "submodule", "add", "-q", library.path, "lib"])
        try await repo.commit("Add library", [:])
        try await repo.nested("lib").git(["reset", "-q", "--hard", "HEAD~1"])
        func history() async throws -> WorktreeHistory { try await repo.reader.history(at: repo.path, baseBranch: nil, bases: [], olderLimit: 10) }
        let entry = try #require(try await repo.reader.changeset(at: repo.path, source: .uncommitted).files.first)
        #expect(entry.submodule?.commits.isEmpty == true && entry.submodule?.droppedCommits == 1)
        #expect(entry.submoduleSummary.contains("1 commit behind the recorded") && entry.submoduleNote != nil)
        var current = try await history()
        #expect(current.uncommittedSummary == "1 submodule behind its recorded commit")
        // Without a remote there is nothing to push to, so no commit is called pushed or not.
        #expect(current.unpushedCount == nil && current.isPushed(current.olderCommits[0].sha) == nil)

        // An edit inside it is work of its own.
        try repo.nested("lib").write("lib.txt", "edited\n")
        let edited = try #require(try await repo.reader.changeset(at: repo.path, source: .uncommitted).files.first)
        #expect(edited.submoduleNote == nil)
        current = try await history()
        #expect(current.onlyOutdatedSubmodules == false && current.uncommittedSummary == "1 changed submodule")
        try repo.write("loose file.txt", "loose\n")
        current = try await history()
        #expect(current.uncommittedFiles == 2 && current.uncommittedSummary == "1 changed file and 1 submodule")

        // Going back on purpose, staged or committed, is an ordinary change.
        try await repo.nested("lib").git(["checkout", "-q", "--", "."])
        try await repo.git(["add", "lib"])
        let staged = try #require(try await repo.reader.changeset(at: repo.path, source: .uncommitted).files.first { $0.submodule != nil })
        #expect(staged.submodule?.droppedCommits == 1 && staged.submoduleNote == nil && staged.submoduleSummary.contains("no longer included"))
        current = try await history()
        #expect(current.uncommittedSubmodules == 1 && current.onlyOutdatedSubmodules == false)
        try await repo.commit("Go back", [:])
        let committed = try await repo.reader.changeset(at: repo.path, source: .commit(sha: repo.head(), repository: nil))
        let back = try #require(committed.files.first { $0.submodule != nil })
        #expect(back.submoduleNote == nil && back.submoduleSummary.contains("no longer included"))
    }

    @Test func submoduleWithNewCommitsIsNotCalledOutdated() async throws {
        let repo = try await Repo(), library = try await Repo(); defer { repo.cleanup(); library.cleanup() }
        try await library.commit("One", ["lib.txt": "one\n"])
        try await repo.git(["-c", "protocol.file.allow=always", "submodule", "add", "-q", library.path, "a folder/\u{301}lib"])
        try await repo.commit("Add library", [:])
        try await repo.nested("a folder/\u{301}lib").commit("Two", ["lib.txt": "two\n"])
        var history = try await repo.reader.history(at: repo.path, baseBranch: nil, bases: [], olderLimit: 10)
        #expect(history.uncommittedSubmodules == 1 && history.onlyOutdatedSubmodules == false && history.uncommittedSummary == "1 changed submodule")
        // Recorded, then left behind: the same path is now found to be outdated.
        try await repo.commit("Update library", [:])
        try await repo.nested("a folder/\u{301}lib").git(["checkout", "-q", "HEAD~1"])
        history = try await repo.reader.history(at: repo.path, baseBranch: nil, bases: [], olderLimit: 10)
        #expect(history.uncommittedSubmodules == 1 && history.onlyOutdatedSubmodules == true)
    }

    @Test func summaryFromAnOlderRuntimeCountsFilesOnly() throws {
        var history = WorktreeHistory(); history.uncommittedFiles = 2; history.unpushed = ["a"]
        let decoded = try JSONDecoder().decode(WorktreeHistory.self, from: JSONEncoder().encode(history))
        #expect(decoded.uncommittedSummary == "2 changed files" && decoded.isPushed("a") == false && decoded.isPushed("b") == nil)
    }

    @Test func requestsCannotReachOutsideTheCheckout() async throws {
        let repo = try await Repo(); defer { repo.cleanup() }
        try await repo.commit("Base", ["a.txt": "one\n"])
        let outside = repo.path + "-outside"
        defer { try? FileManager.default.removeItem(atPath: outside) }
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try Data("secret\n".utf8).write(to: URL(fileURLWithPath: outside + "/file"))
        try FileManager.default.createSymbolicLink(atPath: repo.path + "/link", withDestinationPath: outside)
        for path in ["../secret", "/etc/hosts", "a/../../secret", "a//etc/hosts", "link/file"] {
            var file = ChangedFile(path: path, status: .added); file.untracked = true
            await #expect(throws: ChauffeurError.self) { try await repo.reader.patch(at: repo.path, file: file) }
        }
        let nested = repo.nested("lib")
        try FileManager.default.createDirectory(at: nested.url, withIntermediateDirectories: true); try await nested.git(["init", "-q"])
        var file = ChangedFile(path: "lib/" + outside + "/file", status: .added); file.untracked = true; file.repository = "lib"
        await #expect(throws: ChauffeurError.self) { try await repo.reader.patch(at: repo.path, file: file) }
        for repository in ["..", "missing"] {
            await #expect(throws: ChauffeurError.self) { try await repo.reader.changeset(at: repo.path, source: .commit(sha: repo.head(), repository: repository)) }
        }
        await #expect(throws: (any Error).self) { try await repo.reader.changeset(at: repo.path, source: .commit(sha: "--output=x", repository: nil)) }
    }

    @Test func readingLeavesTheIndexAloneAndSkipsFilesWrittenWithoutChanges() async throws {
        let repo = try await Repo(); defer { repo.cleanup() }
        try await repo.commit("Base", ["same.txt": "one\n", "edited.txt": "one\n"])
        try repo.write("same.txt", "one\n"); try repo.write("edited.txt", "two\n")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: repo.path + "/same.txt")
        let index = repo.url.appendingPathComponent(".git/index"), before = try Data(contentsOf: index)
        let changes = try await repo.reader.changeset(at: repo.path, source: .uncommitted)
        _ = try await repo.reader.history(at: repo.path, baseBranch: nil, bases: [], olderLimit: 10)
        _ = try await repo.reader.patch(at: repo.path, file: #require(changes.files.first))
        #expect(changes.files.map(\.path) == ["edited.txt"])
        #expect(try Data(contentsOf: index) == before)
    }

    @Test func rewritingAFileChangesItsEntryEvenWithTheSameCounts() async throws {
        let repo = try await Repo(); defer { repo.cleanup() }
        try await repo.commit("Base", ["a.txt": "one\n"])
        try repo.write("a.txt", "two\n")
        let first = try await repo.reader.changeset(at: repo.path, source: .uncommitted)
        #expect(try await repo.reader.changeset(at: repo.path, source: .uncommitted) == first)
        try repo.write("a.txt", "six\n")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 5)], ofItemAtPath: repo.path + "/a.txt")
        #expect(try await repo.reader.changeset(at: repo.path, source: .uncommitted) != first)
    }

    @Test func stagedWorkUndoneOnDiskIsStillListed() async throws {
        let repo = try await Repo(); defer { repo.cleanup() }
        try await repo.commit("Base", ["edited.txt": "one\n", "untracked.txt": "kept\n"])
        try repo.write("new.txt", "new\n"); try repo.write("edited.txt", "two\n")
        try await repo.git(["add", "-A"]); try await repo.git(["rm", "-q", "--cached", "untracked.txt"])
        try FileManager.default.removeItem(atPath: repo.path + "/new.txt"); try repo.write("edited.txt", "one\n")
        let files = try await repo.reader.changeset(at: repo.path, source: .uncommitted).files
        #expect(files.filter(\.staged).map(\.path) == ["edited.txt", "new.txt"])
        for file in files where file.staged { #expect(try await ParsedDiff(repo.reader.patch(at: repo.path, file: file)).additions == 1) }
        // Removed from Git but still on disk: two entries with their own diffs.
        let pair = files.filter { $0.path == "untracked.txt" }
        #expect(pair.count == 2 && Set(pair.map(\.id)).count == 2)
        #expect(Set(files.map(\.id)).count == files.count)
    }

    @Test func conflictResolvedToTheCurrentBranchIsListedUntilItIsStaged() async throws {
        let repo = try await Repo(); defer { repo.cleanup() }
        try await repo.commit("Base", ["a.txt": "one\n"])
        try await repo.git(["switch", "-c", "side"]); try await repo.commit("Side", ["a.txt": "side\n"])
        try await repo.git(["switch", "main"]); try await repo.commit("Main", ["a.txt": "main\n"])
        _ = try await repo.run(["merge", "side"])
        try repo.write("a.txt", "main\n")
        let files = try await repo.reader.changeset(at: repo.path, source: .uncommitted).files
        #expect(files.map(\.path) == ["a.txt"] && files.first?.status == .conflicted)
    }

    @Test func fileReplacedByAFolderKeepsTheirDiffsApart() async throws {
        let repo = try await Repo(); defer { repo.cleanup() }
        try await repo.commit("Base", ["config": "old\n"])
        try await repo.git(["rm", "-q", "config"])
        try FileManager.default.createDirectory(atPath: repo.path + "/config", withIntermediateDirectories: true)
        try await repo.commit("Split", ["config/settings.json": "entirely different contents\nand more\n"])
        let files = try await repo.reader.changeset(at: repo.path, source: .commit(sha: repo.head(), repository: nil)).files
        #expect(files.map(\.path) == ["config", "config/settings.json"])
        let diff = try await ParsedDiff(repo.reader.patch(at: repo.path, file: files[0]))
        #expect(diff.deletions == 1 && diff.additions == 0)
    }

    @Test func untrackedFilesInFoldersWithAccentsAreShown() async throws {
        let repo = try await Repo(); defer { repo.cleanup() }
        try await repo.commit("Base", ["a.txt": "one\n"])
        for folder in ["caf\u{E9}", "re\u{301}sume\u{301}/deep"] {
            try FileManager.default.createDirectory(atPath: repo.path + "/" + folder, withIntermediateDirectories: true)
            try repo.write(folder + "/note.txt", "note\n")
        }
        let files = try await repo.reader.changeset(at: repo.path, source: .uncommitted).files
        #expect(files.count == 2)
        for file in files { #expect(try await ParsedDiff(repo.reader.patch(at: repo.path, file: file)).additions == 1) }
    }

    @Test func stagedRenameCountsAsOneFileInBothPlaces() async throws {
        let repo = try await Repo(); defer { repo.cleanup() }
        try await repo.commit("Base", ["a.txt": "one\ntwo\nthree\n", "b.txt": "one\n"])
        try await repo.git(["mv", "a.txt", "c.txt"]); try repo.write("b.txt", "two\n")
        #expect(try await repo.reader.history(at: repo.path, baseBranch: nil, bases: [], olderLimit: 10).uncommittedFiles == 2)
        #expect(try await repo.reader.changeset(at: repo.path, source: .uncommitted).files.count == 2)
    }

    @Test func largePatchesAreCutOffInsteadOfFailing() async throws {
        let repo = try await Repo(); defer { repo.cleanup() }
        try await repo.commit("Base", ["a.txt": "one\n"])
        try repo.write("huge.txt", String(repeating: "0123456789\n", count: 200_000))
        let file = try #require(try await repo.reader.changeset(at: repo.path, source: .uncommitted).files.first)
        let diff = try await ParsedDiff(repo.reader.patch(at: repo.path, file: file))
        #expect(file.additions == nil && diff.truncated && !diff.lines.isEmpty)
    }
}

private struct Repo {
    let url: URL
    var path: String { url.path }
    let reader = WorktreeChangesReader()
    init() async throws {
        url = URL(fileURLWithPath: Paths.canonical("/tmp")).appendingPathComponent("chauffeur-changes-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try await git(["init", "-q", "-b", "main"])
    }
    private init(url: URL) { self.url = url }
    func nested(_ path: String) -> Repo { Repo(url: url.appendingPathComponent(path)) }
    func cleanup() { try? FileManager.default.removeItem(at: url) }
    func run(_ arguments: [String]) async throws -> CommandResult {
        try await ProcessRunner.run("/usr/bin/git", ["-C", path, "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "-c", "user.name=Fixture Author", "-c", "user.email=fixture@example.invalid"] + arguments,
                                    environment: ["PATH": "/usr/bin:/bin", "HOME": NSTemporaryDirectory()])
    }
    func git(_ arguments: [String]) async throws {
        let result = try await run(arguments)
        try #require(result.status == 0, "Git fixture failed: \(arguments) \(result.error)")
    }
    func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: url.appendingPathComponent(name)) }
    func commit(_ message: String, _ files: [String: String]) async throws {
        for (name, text) in files { try write(name, text) }
        try await git(["add", "-A"]); try await git(["commit", "-q", "-m", message])
    }
    func head() async throws -> String { try await run(["rev-parse", "HEAD"]).output.trimmingCharacters(in: .newlines) }
}
