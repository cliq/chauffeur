import XCTest
import ChauffeurRemoteProtocol
import ChauffeurRemoteClient
@testable import Chauffeur

@MainActor
final class WorktreeReviewTests: XCTestCase {
    /// Stands in for the Mac. A held query waits until it is released, to answer out of order.
    private final class Host {
        var history = WorktreeHistory()
        var changeset = Changeset()
        var error: RemoteClientError?
        var requests: [WorktreeChangesRequest] = []
        var held: [CheckedContinuation<Void, Never>] = []
        var holdNext = false
        var holdChangeset = false

        func answer(_ request: WorktreeChangesRequest) async throws -> WorktreeChangesReply {
            requests.append(request)
            let (history, changeset, error) = (history, changeset, error)
            if holdChangeset, case .changeset = request.query { holdChangeset = false; await withCheckedContinuation { held.append($0) } }
            if holdNext { holdNext = false; await withCheckedContinuation { held.append($0) } }
            if let error { throw error }
            switch request.query {
            case .history: return try WorktreeChangesReply(content: .history(history), knownVersion: request.knownVersion)
            case .changeset: return try WorktreeChangesReply(content: .changeset(changeset), knownVersion: request.knownVersion)
            case .patch: return try WorktreeChangesReply(content: .patch(FilePatch(text: "@@ -0,0 +1 @@\n+new\n", truncated: false)), knownVersion: nil)
            }
        }
        var changesetSources: [ChangesetSource] { requests.compactMap { if case .changeset(let source) = $0.query { source } else { nil } } }
    }

    private func make() -> (WorktreeReview, Host) {
        let host = Host()
        host.history = Self.history(head: "head1", commits: ["head1"])
        host.changeset.files = [ChangedFile(path: "a.txt", status: .modified)]
        return (WorktreeReview(projectID: UUID(), folderID: UUID(), path: "/repo", name: "feature") { try await host.answer($0) }, host)
    }
    private static func history(head: String, commits: [String]) -> WorktreeHistory {
        var history = WorktreeHistory()
        history.head = head; history.baseBranch = "main"; history.mergeBase = "base"
        history.branchCommits = commits.map(commit); history.branchCommitCount = commits.count
        return history
    }
    private static func commit(_ sha: String) -> CommitSummary {
        let date = Date(timeIntervalSince1970: 1_000)
        return CommitSummary(sha: sha, tree: "t", parents: [], author: "Sam", authorEmail: "", authorDate: date, committer: "Sam", committerEmail: "", committerDate: date, refs: [], subject: sha)
    }

    func testACommitIsReadOnceAndUncommittedWorkEachTime() async {
        let (review, host) = make()
        for _ in 0..<3 { await review.refresh(.commit(sha: "head1")) }
        XCTAssertEqual(host.changesetSources, [.commit(sha: "head1", repository: nil)])
        host.requests = []
        for _ in 0..<3 { await review.refresh(.uncommitted) }
        XCTAssertEqual(host.changesetSources.count, 3)
        await review.refresh(.commit(sha: "head1"), force: true)
        XCTAssertEqual(host.changesetSources.count, 4)
    }

    func testTheBranchIsReadAgainWhenItMovesAndEmptiesWithoutCommits() async {
        let (review, host) = make()
        await review.refresh(.branch)
        await review.refresh(.branch)
        XCTAssertEqual(host.changesetSources, [.branch(mergeBase: "base", head: "head1")])
        host.history = Self.history(head: "head2", commits: ["head2", "head1"])
        await review.refresh(.branch)
        XCTAssertEqual(host.changesetSources.last, .branch(mergeBase: "base", head: "head2"))
        host.history = Self.history(head: "base", commits: [])
        await review.refresh(.branch)
        XCTAssertEqual(review.entry(.branch).changeset?.files, [])
    }

    func testASlowReplyNeverReplacesANewerOne() async {
        let (review, host) = make()
        host.holdNext = true
        let slow = Task { await review.refreshHistory() }
        while host.held.isEmpty { await Task.yield() }
        host.history = Self.history(head: "head2", commits: ["head2"])
        await review.refreshHistory()
        host.held.removeFirst().resume()
        await slow.value
        XCTAssertEqual(review.history?.head, "head2")
    }

    func testOverlappingRequestsForTheSameVersionEndOnTheLatestContent() async {
        let (review, host) = make()
        await review.refresh(.uncommitted)
        let first = host.changeset
        // Asked while the phone holds the first version: one reply brings new content, the later one says “unchanged”.
        host.changeset.files = [ChangedFile(path: "b.txt", status: .added)]
        host.holdChangeset = true
        let moved = Task { await review.refresh(.uncommitted, force: true) }
        while host.held.count < 1 { await Task.yield() }
        host.changeset = first
        host.holdChangeset = true
        let back = Task { await review.refresh(.uncommitted, force: true) }
        while host.held.count < 2 { await Task.yield() }
        host.held.removeFirst().resume(); await moved.value
        host.held.removeFirst().resume(); await back.value
        await review.refresh(.uncommitted)
        XCTAssertEqual(review.entry(.uncommitted).changeset?.files.map(\.path), ["a.txt"])
    }

    func testAnErrorKeepsWhatWasReadAndClearsOnceItWorks() async {
        let (review, host) = make()
        await review.refresh(.uncommitted)
        host.error = .timeout
        await review.refresh(.uncommitted)
        XCTAssertNotNil(review.entry(.uncommitted).error)
        XCTAssertNotNil(review.historyError)
        XCTAssertEqual(review.entry(.uncommitted).changeset?.files.count, 1)
        host.error = nil
        await review.refresh(.uncommitted)
        XCTAssertNil(review.entry(.uncommitted).error)
        XCTAssertNil(review.historyError)
    }

    func testShowingOlderCommitsStopsAtTheMostTheMacLists() async {
        let (review, host) = make()
        host.history.hasMoreOlder = true
        await review.refreshHistory()
        XCTAssertTrue(review.canShowOlder)
        for _ in 0..<20 { await review.showOlder() }
        XCTAssertFalse(review.canShowOlder)
        guard case .history(let limit)? = host.requests.last?.query else { return XCTFail("Missing request") }
        XCTAssertEqual(limit, WorktreeChangesRequest.maxOlderCommits)
    }

    func testSubmoduleFilesFollowTheirSubmoduleAndTheRestComesLast() {
        func file(_ path: String, in repository: String? = nil) -> ChangedFile {
            var file = ChangedFile(path: path, status: .modified); file.repository = repository; return file
        }
        var library = ChangedFile(path: "libs/core", status: .modified); library.submodule = SubmoduleChange(from: "a", to: "b")
        var nested = ChangedFile(path: "libs/core/deps/x", status: .modified); nested.submodule = SubmoduleChange(from: "c", to: "d"); nested.repository = "libs/core"
        var changeset = Changeset()
        changeset.files = [file("a.txt"), library, file("libs/core/one.c", in: "libs/core"), nested, file("libs/core/deps/x/two.c", in: "libs/core/deps/x"), file("z.txt")]
        let sections = ChangesetSection.sections(changeset)
        XCTAssertEqual(sections.map { $0.submodule?.path }, ["libs/core", "libs/core/deps/x", nil])
        XCTAssertEqual(ChangesetSection.files(changeset).map(\.path), ["libs/core/one.c", "libs/core/deps/x/two.c", "a.txt", "z.txt"])

        // Opened from inside a submodule, its files have no submodule entry to go under.
        changeset.files = [file("libs/core/one.c", in: "libs/core")]
        XCTAssertEqual(ChangesetSection.sections(changeset).map(\.submodule), [nil])
        XCTAssertEqual(ChangesetSection.sections(changeset)[0].files.count, 1)
    }

    func testAPushedSubmoduleCommitIsToldApart() async {
        let (review, host) = make()
        var library = ChangedFile(path: "libs/core", status: .modified)
        var change = SubmoduleChange(from: "a", to: "b")
        change.commits = [.init(sha: "new", author: "Sam", subject: "New", unpushed: true), .init(sha: "old", author: "Sam", subject: "Old", unpushed: false)]
        library.submodule = change
        host.changeset.files = [library]
        await review.refresh(.uncommitted)
        XCTAssertTrue(review.isUnpushed("new", inSubmodule: "libs/core"))
        XCTAssertFalse(review.isUnpushed("old", inSubmodule: "libs/core"))
        XCTAssertFalse(review.isUnpushed("new", inSubmodule: "libs/other"))

        // Pushing changes no commit, so it is looked for while something is still to be pushed.
        await review.refresh(.commit(sha: "head1"))
        change.commits[0].unpushed = false
        library.submodule = change
        host.changeset.files = [library]
        await review.refresh(.commit(sha: "head1"))
        XCTAssertFalse(review.isUnpushed("new", inSubmodule: "libs/core"))
        let reads = host.changesetSources.count
        await review.refresh(.commit(sha: "head1"))
        XCTAssertEqual(host.changesetSources.count, reads)
    }
}
