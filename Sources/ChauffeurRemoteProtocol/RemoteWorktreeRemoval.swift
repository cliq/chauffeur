import Foundation

/// An agent asked to remove a worktree in use: the one it works in, which ends its own session, or
/// one where other sessions run, which ends them. It waits for the user to approve or decline it in
/// the Mac app or on a phone.
public struct WorktreeRemovalRequest: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    /// The session the removal ends; the first of `endingSessionTitles` when it ends several.
    public var sessionID: UUID
    public var sessionTitle: String
    /// The session that asked, when it asked to remove a worktree other sessions use. Nil when an
    /// agent asked to remove its own, and from Macs before `worktree.removal.others.v1`.
    public var requesterTitle: String?
    /// Every session the removal ends, `sessionTitle` first. Nil when it ends only that one.
    public var endingSessionTitles: [String]?
    public var worktreeID: UUID
    public var path: String
    public var branch: String?
    /// What happens to the branch, when the checkout is on one.
    public var branchOutcome: String?
    /// What the removal loses, as the agent's preview listed it.
    public var lost: [String]
    public var requestedAt: Date
    public init(id: UUID = UUID(), sessionID: UUID, sessionTitle: String, requesterTitle: String? = nil, endingSessionTitles: [String]? = nil,
                worktreeID: UUID, path: String, branch: String?, branchOutcome: String?, lost: [String], requestedAt: Date = Date()) {
        self.id = id; self.sessionID = sessionID; self.sessionTitle = sessionTitle; self.requesterTitle = requesterTitle
        self.endingSessionTitles = endingSessionTitles; self.worktreeID = worktreeID
        self.path = path; self.branch = branch; self.branchOutcome = branchOutcome; self.lost = lost; self.requestedAt = requestedAt
    }

    /// True when another session asked, so the sessions it ends aren't the one asking.
    public var askedByAnotherSession: Bool { requesterTitle != nil }
    /// The sessions the removal ends.
    public var endingTitles: [String] { endingSessionTitles ?? [sessionTitle] }
}

/// The user's answer to a `WorktreeRemovalRequest`. Approving ends the session and removes the worktree;
/// declining keeps both. An answer to a request that is gone does nothing.
public struct AnswerWorktreeRemovalRequest: Codable, Equatable, Sendable {
    public var requestID: UUID
    public var approve: Bool

    public init(requestID: UUID, approve: Bool) {
        self.requestID = requestID; self.approve = approve
    }
}
