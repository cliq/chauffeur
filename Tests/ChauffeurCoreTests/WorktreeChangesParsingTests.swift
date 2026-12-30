import Foundation
import Testing
import ChauffeurCore

struct WorktreeChangesParsingTests {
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

    @Test func windowsSavedBeforeTheChangesViewOpenOnSessions() throws {
        var state = WindowState(projectID: UUID()); state.showsChanges = true
        var object = try #require(JSONSerialization.jsonObject(with: JSONCoding.encode(state)) as? [String: Any])
        #expect(try JSONCoding.decode(WindowState.self, from: JSONCoding.encode(state)).showsChanges)
        object.removeValue(forKey: "showsChanges")
        #expect(try !JSONCoding.decode(WindowState.self, from: JSONSerialization.data(withJSONObject: object)).showsChanges)
    }
}
