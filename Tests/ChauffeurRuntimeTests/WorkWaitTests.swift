import Foundation
import Testing
import ChauffeurCore
@testable import ChauffeurRuntimeKit

struct WorkWaitTests {
    private struct Fixture {
        let root: URL, ledger: Ledger, coordinator: Caller, token: String, peer: Caller
        let delegation: Delegation, worker: Caller
        var child: Session
        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }
    private func fixture() async throws -> Fixture {
        let root = URL(fileURLWithPath: "/tmp/chauffeur-work-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let ledger = try Ledger(path: root.appendingPathComponent("ledger.sqlite").path)
        let coordinator = LedgerTests().session(project: UUID(), group: UUID())
        let peer = LedgerTests().session(project: coordinator.projectID, group: coordinator.groupID)
        for session in [coordinator, peer] { try await ledger.register(session) }
        let token = try await ledger.issueGrant(sessionID: coordinator.id)
        let coordinatorCaller = try await ledger.authenticate(token)
        let (delegation, _) = try await ledger.reserveDelegation(caller: coordinatorCaller, task: "Audit", presetID: UUID(), folderID: UUID(), shareCheckout: true, retryKey: "worker", limit: 4)
        var child = LedgerTests().session(project: coordinator.projectID, group: coordinator.groupID, parent: coordinator.id)
        child.id = delegation.childID; child.title = "Dependency audit"; child.state = .running
        try await ledger.register(child)
        return Fixture(root: root, ledger: ledger, coordinator: coordinatorCaller, token: token,
                       peer: try await ledger.authenticate(ledger.issueGrant(sessionID: peer.id)), delegation: delegation,
                       worker: try await ledger.authenticate(ledger.issueGrant(sessionID: child.id)), child: child)
    }
    private func waiting(_ ledger: Ledger, count: Int = 1) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await ledger.pendingWorkWaitCount != count && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await ledger.pendingWorkWaitCount == count)
    }

    @Test func aResultIsPrintedDeliveredAndKeptOnTheDelegation() async throws {
        let f = try await fixture(); defer { f.cleanup() }
        let wait = Task { try await f.ledger.waitForWork(token: f.token, milestones: true, timeoutSeconds: 60) }
        try await waiting(f.ledger)
        // A worker finishing its turn after reporting is covered by the result itself.
        let message = try await f.ledger.reportResult(caller: f.worker, delegationID: f.delegation.id, result: "Audit complete: 3 pods", retryKey: "r1")
        let report = try await wait.value
        #expect(report.reason == .work && report.queuedMessages == 0 && report.workers.isEmpty)
        #expect(report.results == [WorkReport.Result(messageID: message.id, delegationID: f.delegation.id, worker: "Dependency audit", body: "Audit complete: 3 pods")])
        #expect(try await f.ledger.message(message.id, caller: f.coordinator).state == .acknowledged)
        #expect(try await f.ledger.delegation(f.delegation.id, caller: f.coordinator).result == "Audit complete: 3 pods")
        #expect(try await f.ledger.inbox(caller: f.coordinator).isEmpty, "Nothing is delivered twice")
        #expect(WorkReportFormatter.text(report).contains("Audit complete: 3 pods"))
    }

    @Test func peerMailAndOversizedResultsStayQueuedAndAreCounted() async throws {
        let f = try await fixture(); defer { f.cleanup() }
        let big = String(repeating: "x", count: WorkReport.printedResultBudget + 1)
        let result = try await f.ledger.reportResult(caller: f.worker, delegationID: f.delegation.id, result: big, retryKey: "big")
        let mail = try await f.ledger.send(caller: f.peer, recipientID: f.coordinator.sessionID, body: "Peer note", retryKey: "peer")
        let report = try await f.ledger.waitForWork(token: f.token, milestones: true, timeoutSeconds: 60)
        #expect(report.results.isEmpty && report.queuedMessages == 2, "Already-queued mail answers at once")
        for id in [result.id, mail.id] { #expect(try await f.ledger.message(id, caller: f.coordinator).state == .queued) }
        #expect(!WorkReportFormatter.text(report).contains("Peer note"))
    }

    @Test func mentionedMailDoesNotEndEveryPluginWaitAtOnce() async throws {
        let f = try await fixture(); defer { f.cleanup() }
        let (ledger, token) = (f.ledger, f.token)
        let big = String(repeating: "x", count: WorkReport.printedResultBudget + 1)
        _ = try await ledger.reportResult(caller: f.worker, delegationID: f.delegation.id, result: big, retryKey: "big")
        _ = try await ledger.send(caller: f.peer, recipientID: f.coordinator.sessionID, body: "Peer note", retryKey: "peer")
        // The Stop hook mentioned both, the model ended its turn without reading them, and the plugin starts its waiter.
        #expect(try await ledger.claimInboxHint(caller: f.coordinator, event: "Stop", newTurn: true).count == 2)
        #expect(try await ledger.waitForWork(token: token, milestones: true, timeoutSeconds: 1, unmentionedMailOnly: true).reason == .timeout)
        // Claude's waiter is unchanged: the model decides whether to wait again.
        #expect(try await ledger.waitForWork(token: token, milestones: true, timeoutSeconds: 1).queuedMessages == 2)

        // Mail no hook mentioned ends one wait, and only that one.
        _ = try await ledger.send(caller: f.peer, recipientID: f.coordinator.sessionID, body: "Second note", retryKey: "peer-2")
        let first = try await ledger.waitForWork(token: token, milestones: true, timeoutSeconds: 1, unmentionedMailOnly: true)
        #expect(first.reason == .work && first.queuedMessages == 1)
        let wait = Task { try await ledger.waitForWork(token: token, milestones: true, timeoutSeconds: 60, unmentionedMailOnly: true) }
        try await waiting(ledger)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await ledger.pendingWorkWaitCount == 1, "Mail an earlier wait reported doesn't end the next one")
        _ = try await ledger.send(caller: f.peer, recipientID: f.coordinator.sessionID, body: "Third note", retryKey: "peer-3")
        let next = try await wait.value
        #expect(next.reason == .work && next.queuedMessages == 1)
        #expect(try await ledger.inbox(caller: f.coordinator).count == 4, "Everything stays in the inbox for chauffeur_inbox")
    }

    @Test func workerStateChangesWakeButOnlyForThisCoordinatorsWorkers() async throws {
        var f = try await fixture(); defer { f.cleanup() }
        let (ledger, token) = (f.ledger, f.token)
        let wait = Task { try await ledger.waitForWork(token: token, milestones: true, timeoutSeconds: 60) }
        try await waiting(f.ledger)
        f.child.state = .failed
        try await f.ledger.register(f.child)
        let report = try await wait.value
        #expect(report.workers == [WorkReport.Worker(delegationID: f.delegation.id, worker: "Dependency audit", state: .failed)])
        #expect(WorkReportFormatter.text(report).contains("is now failed"))
    }

    @Test func aWorkerWaitingForAMessageIsReportedOnceAsWaitingThenAsFinished() async throws {
        var f = try await fixture(); defer { f.cleanup() }
        let (ledger, token) = (f.ledger, f.token)
        // The worker asks its coordinator to wake it, then ends its turn.
        try await f.ledger.awaitMessage(caller: f.worker, from: f.coordinator.sessionID, until: Date().addingTimeInterval(Ledger.replyWaitLimit))
        let first = Task { try await ledger.waitForWork(token: token, milestones: true, timeoutSeconds: 60) }
        try await waiting(f.ledger)
        f.child.state = .turnFinished
        try await f.ledger.register(f.child)
        let waitingReport = try await first.value
        #expect(waitingReport.workers == [WorkReport.Worker(delegationID: f.delegation.id, worker: "Dependency audit", state: .turnFinished, awaitingMessageFrom: ["you"])])
        let text = WorkReportFormatter.text(waitingReport)
        #expect(text.contains("wait for a message from you") && text.contains("isn't finished"))

        // Waiting again while it still waits doesn't return at once.
        let timedOut = try await f.ledger.waitForWork(token: f.token, milestones: true, timeoutSeconds: 1)
        #expect(timedOut.reason == .timeout)

        // The answer wakes it; when it finishes its turn without the wait, that is news.
        let second = Task { try await ledger.waitForWork(token: token, milestones: true, timeoutSeconds: 60) }
        try await waiting(f.ledger)
        _ = try await f.ledger.send(caller: f.coordinator, recipientID: f.worker.sessionID, body: "Console is back", retryKey: "back")
        _ = try await f.ledger.inbox(caller: f.worker)
        #expect(try await !f.ledger.isAwaitingMessage(sessionID: f.worker.sessionID))
        f.child.state = .running
        try await f.ledger.register(f.child)
        f.child.state = .turnFinished
        try await f.ledger.register(f.child)
        let finished = try await second.value
        #expect(finished.workers == [WorkReport.Worker(delegationID: f.delegation.id, worker: "Dependency audit", state: .turnFinished)])
    }

    @Test func aCoordinatorWaitsOnlyForWorkersAwaitingSomeoneElse() async throws {
        let f = try await fixture(); defer { f.cleanup() }
        let until = Date().addingTimeInterval(Ledger.replyWaitLimit)
        try await f.ledger.awaitMessage(caller: f.worker, from: f.peer.sessionID, until: until)
        #expect(try await f.ledger.isAwaitingOnlyOthers(sessionID: f.worker.sessionID, besides: f.coordinator.sessionID))
        try await f.ledger.awaitMessage(caller: f.worker, from: nil, until: until)
        #expect(try await !f.ledger.isAwaitingOnlyOthers(sessionID: f.worker.sessionID, besides: f.coordinator.sessionID), "The coordinator could answer")
    }

    @Test func aFollowUpEndsTheWorkersOldWaits() async throws {
        let f = try await fixture(); defer { f.cleanup() }
        try await f.ledger.awaitMessage(caller: f.worker, from: f.peer.sessionID, until: Date().addingTimeInterval(Ledger.replyWaitLimit))
        let (receipt, _) = try await f.ledger.reserveOperation(caller: f.coordinator, delegationID: f.delegation.id, kind: "follow_up", arguments: .object(["expectedTurnID": .string(f.delegation.currentTurnID.uuidString)]), retryKey: "fix")
        var operation = receipt
        _ = try await f.ledger.beginTurn(caller: f.coordinator, operation: &operation, retryKey: "fix")
        #expect(try await !f.ledger.isAwaitingMessage(sessionID: f.worker.sessionID))
    }

    @Test func milestonesWakeButActivityTextDoesNot() async throws {
        var f = try await fixture(); defer { f.cleanup() }
        let path = f.root.appendingPathComponent("progress.json")
        func write(_ now: String, _ state: String) throws {
            let data = try JSONSerialization.data(withJSONObject: ["title": "Audit", "now": now, "updated": "2026-09-23T10:00:00Z",
                "phases": [["title": "Inventory", "detail": "", "state": state, "steps": []]]])
            try data.write(to: path, options: .atomic)
        }
        try write("Starting", "active")
        f.child.progress = ProgressRegistration(jsonPath: path.path)
        try await f.ledger.register(f.child)
        let (ledger, token) = (f.ledger, f.token)
        let wait = Task { try await ledger.waitForWork(token: token, milestones: true, timeoutSeconds: 60) }
        defer { wait.cancel() }
        try await waiting(f.ledger)
        try write("Reading Podfile", "active")
        try await Task.sleep(for: .milliseconds(700))
        #expect(await f.ledger.pendingWorkWaitCount == 1)
        try write("Reading Podfile", "done")
        let report = try await wait.value
        #expect(report.milestones == ["Dependency audit"] && report.results.isEmpty)
    }

    @Test func timeoutReplacementRevocationAndAGoneProcessEndTheWait() async throws {
        let f = try await fixture(); defer { f.cleanup() }
        let timedOut = try await f.ledger.waitForWork(token: f.token, milestones: true, timeoutSeconds: 1)
        #expect(timedOut.reason == .timeout && timedOut.isEmpty)

        let first = Task { try await f.ledger.waitForWork(token: f.token, milestones: true, timeoutSeconds: 60) }
        try await waiting(f.ledger)
        let second = Task { try await f.ledger.waitForWork(token: f.token, milestones: true, timeoutSeconds: 60) }
        #expect(try await first.value.reason == .replaced)
        try await waiting(f.ledger)
        try await f.ledger.revoke(sessionID: f.coordinator.sessionID)
        #expect(try await second.value.reason == .ended)

        let fresh = try await fixture(); defer { fresh.cleanup() }
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run(); process.waitUntilExit()
        let start = ContinuousClock.now
        let gone = try await fresh.ledger.waitForWork(token: fresh.token, milestones: true, timeoutSeconds: 60, processID: process.processIdentifier)
        #expect(gone.reason == .ended && start.duration(to: .now) < .seconds(6))
        #expect(await fresh.ledger.pendingWorkWaitCount == 0)
        #expect(await fresh.ledger.pendingInboxWaitCount == 0)
    }
}

struct ResultWakeFilterTests {
    private func pair(_ state: SessionState, _ delegationState: DelegationState) -> (Delegation, Session) {
        var child = LedgerTests().session(project: UUID(), group: UUID(), parent: UUID())
        child.state = state
        var item = Delegation(scope: GroupScope(projectID: child.projectID, groupID: child.groupID), parentID: child.parentID!, childID: child.id,
                              task: "T3.0", presetID: UUID(), folderID: UUID(), shareCheckout: true)
        item.state = delegationState
        return (item, child)
    }

    @Test func aWorkerThatStoppedWithoutReportingWakesTheCoordinator() {
        for state in [SessionState.exited, .failed, .interrupted] {
            let (item, child) = pair(state, .running)
            #expect(RuntimeCoordinator.stopNeedsWake(item, child: child, closing: false))
        }
        let (item, child) = pair(.turnFinished, .running)
        #expect(!RuntimeCoordinator.stopNeedsWake(item, child: child, closing: false))
    }

    @Test func reportedOrDeliberatelyClosedWorkersDoNot() {
        let (reported, child) = pair(.interrupted, .resultReported)
        #expect(!RuntimeCoordinator.stopNeedsWake(reported, child: child, closing: false))
        // Accepting a result closes the worker: the delegation becomes `exited` and the session `interrupted`.
        var accepted = pair(.interrupted, .exited)
        accepted.0.closureOutcome = "accepted"
        #expect(!RuntimeCoordinator.stopNeedsWake(accepted.0, child: accepted.1, closing: false))
        var closedSession = pair(.interrupted, .exited)
        closedSession.1.closureOutcome = "abandoned"
        #expect(!RuntimeCoordinator.stopNeedsWake(closedSession.0, child: closedSession.1, closing: false))
        // While the close is still running, before either record says so.
        let closing = pair(.interrupted, .running)
        #expect(!RuntimeCoordinator.stopNeedsWake(closing.0, child: closing.1, closing: true))
    }
}
