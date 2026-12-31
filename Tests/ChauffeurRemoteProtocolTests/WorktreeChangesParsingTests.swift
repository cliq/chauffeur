import Foundation
import Testing
@testable import ChauffeurRemoteProtocol

struct WorktreeChangesParsingTests {
    /// A path can be removed from Git and still be on disk. The IDs also used to crash optimized builds: check with `swift test -c release`.
    @Test func trackedAndUntrackedEntriesOfOnePathHaveTheirOwnIDs() throws {
        for path in ["a.txt", "docs/advisor.md", "Prototypes/claude_advisor_probe.py"] {
            var changeset = Changeset()
            changeset.files = [ChangedFile(path: path, status: .deleted), ChangedFile(path: path, status: .added)]
            changeset.files[1].untracked = true
            let decoded = try JSONDecoder().decode(Changeset.self, from: JSONEncoder().encode(changeset))
            #expect(decoded.files.map(\.id) == [path, "untracked\0\(path)"])
        }
    }

    @Test func numbersLinesAndKeepsContentThatLooksLikeHeaders() {
        let diff = ParsedDiff(FilePatch(text: "diff --git a/x b/x\nold mode 100644\nnew mode 100755\n--- a/x\n+++ b/x\n@@ -3,3 +3,3 @@ func x() {\n same\n--- old\n+++ new\n\n\\ No newline at end of file\n@@ -20 +20,0 @@\n-gone\n", truncated: false))
        #expect(diff.hunks == 2 && diff.additions == 1 && diff.deletions == 2 && diff.modeChange == "100644 → 100755")
        #expect(diff.lines.map(\.kind) == [.hunk, .context, .deletion, .addition, .context, .note, .hunk, .deletion])
        #expect(diff.lines.map(\.old) == [nil, 3, 4, nil, 5, nil, nil, 20])
        #expect(diff.lines.map(\.new) == [nil, 3, nil, 4, 5, nil, nil, nil])
        #expect(diff.lines[2].text == "-- old" && diff.lines[3].text == "++ new")
    }

    @Test func cutOffPatchDropsItsPartialLastLine() {
        let diff = ParsedDiff(FilePatch(text: "@@ -0,0 +1,9 @@\n+one\n+tw", truncated: true))
        #expect(diff.lines.map(\.text).last == "one" && diff.truncated)
    }

    @Test func decorationsBecomeRefs() {
        #expect(CommitSummary.refs(decoration: "HEAD -> refs/heads/fix/a, tag: refs/tags/v1, refs/remotes/origin/fix/a, refs/remotes/origin/HEAD, refs/stash")
            == [.init(.head, "HEAD"), .init(.branch, "fix/a"), .init(.tag, "v1"), .init(.remote, "origin/fix/a")])
        #expect(CommitSummary.refs(decoration: "").isEmpty)
        #expect(CommitSummary.initials("Ada King Lovelace") == "AL" && CommitSummary.initials("bot") == "B" && CommitSummary.initials("") == "")
    }

    @Test func repliesLeaveOutContentThePhoneAlreadyHas() throws {
        var history = WorktreeHistory(); history.unpushed = Set((1...40).map { "commit\($0)" })
        let first = try WorktreeChangesReply(content: .history(history), knownVersion: nil)
        #expect(first.content == .history(history))
        // The same set built in another order must not read as a change.
        history.unpushed = Set((1...40).reversed().map { "commit\($0)" })
        #expect(try WorktreeChangesReply(content: .history(history), knownVersion: first.version) == WorktreeChangesReply(version: first.version, content: nil))
        history.unpushed.remove("commit7")
        #expect(try WorktreeChangesReply(content: .history(history), knownVersion: first.version).content == .history(history))
    }

    @Test func contentTooLargeForAFrameIsShortenedAndSaysSo() throws {
        let line = "+" + String(repeating: "\u{1}é", count: 20) + "\n"
        let patch = FilePatch(text: "@@ -0,0 +1,2000 @@\n" + String(repeating: line, count: 2000), truncated: false)
        guard case .patch(let short)? = try WorktreeChangesReply(content: .patch(patch), knownVersion: nil, limit: 50_000).content else { Issue.record("Missing patch"); return }
        #expect(short.truncated && encodedSize(short) < 50_000)
        // The half-cut last line is dropped rather than shown broken.
        #expect(ParsedDiff(short).lines.dropFirst().allSatisfy { $0.text + "\n" == line.dropFirst() })

        var changeset = Changeset(); changeset.files = (0..<1000).map { ChangedFile(path: "folder/file\($0).txt", status: .modified) }; changeset.omittedFiles = 5
        guard case .changeset(let fewer)? = try WorktreeChangesReply(content: .changeset(changeset), knownVersion: nil, limit: 20_000).content else { Issue.record("Missing changeset"); return }
        #expect(fewer.files.count + fewer.omittedFiles == 1005 && fewer.files == Array(changeset.files.prefix(fewer.files.count)) && !fewer.files.isEmpty)

        func commit(_ index: Int) -> CommitSummary {
            CommitSummary(sha: "\(index)", tree: "", parents: [], author: "", authorEmail: "", authorDate: .now, committer: "", committerEmail: "", committerDate: .now, refs: [], subject: "")
        }
        var history = WorktreeHistory(); history.branchCommits = [commit(0)]; history.olderCommits = (1...500).map(commit); history.hasMoreOlder = true; history.unpushed = ["0", "500"]
        guard case .history(let recent)? = try WorktreeChangesReply(content: .history(history), knownVersion: nil, limit: 20_000).content else { Issue.record("Missing history"); return }
        #expect(recent.branchCommits.count == 1 && (1..<500).contains(recent.olderCommits.count) && !recent.hasMoreOlder && recent.isCut == true && recent.unpushed == ["0"])

        #expect(throws: RemoteError.self) { try WorktreeChangesReply(content: .changeset(Changeset()), knownVersion: nil, limit: 1) }
    }
    private func encodedSize(_ value: some Encodable) -> Int { (try? RemoteJSON.encode(value).count) ?? .max }
}
