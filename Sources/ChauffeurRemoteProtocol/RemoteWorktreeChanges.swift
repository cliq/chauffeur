import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Asks for one part of a checkout's Changes view.
public struct WorktreeChangesRequest: Codable, Equatable, Sendable {
    public enum Query: Codable, Equatable, Sendable {
        /// The commits, with up to `olderLimit` of those already in the base branch.
        case history(olderLimit: Int)
        case changeset(ChangesetSource)
        /// One file's diff, naming the file as its changeset listed it.
        case patch(ChangedFile)
    }
    /// The most older commits the Mac lists for a phone.
    public static let maxOlderCommits = 1000

    public var projectID: UUID
    public var folderID: UUID
    public var path: String
    public var query: Query
    /// The `version` of the last reply to the same query; the Mac answers without `content` when it still holds.
    public var knownVersion: String?

    public init(projectID: UUID, folderID: UUID, path: String, query: Query, knownVersion: String? = nil) {
        self.projectID = projectID; self.folderID = folderID; self.path = path; self.query = query; self.knownVersion = knownVersion
    }
}

public struct WorktreeChangesReply: Codable, Equatable, Sendable {
    public enum Content: Codable, Equatable, Sendable {
        case history(WorktreeHistory)
        case changeset(Changeset)
        case patch(FilePatch)
    }
    /// Names the content, so a phone that polls is sent it only when it changed.
    public var version: String
    /// `nil` means nothing changed since `knownVersion`.
    public var content: Content?

    public init(version: String, content: Content?) { self.version = version; self.content = content }

    /// Shortens content that would not fit in one frame, leaving room for the response around it.
    public init(content: Content, knownVersion: String?, limit: Int = Int(RemoteFraming.maxPayloadBytes) - 4096) throws {
        var content = content
        var data = try RemoteJSON.encode(content)
        while data.count > limit {
            guard let shorter = content.shortened() else {
                throw RemoteError(code: "changes_too_large", message: "These changes are too large to send to this device. Review them on the Mac.")
            }
            content = shorter
            data = try RemoteJSON.encode(content)
        }
        let version = try content.version(encoded: data)
        self.init(version: version, content: version == knownVersion ? nil : content)
    }
}

extension WorktreeChangesReply.Content {
    /// About half the content, marked as incomplete; `nil` when there is nothing left to leave out.
    func shortened() -> Self? {
        switch self {
        case .history(var history):
            if history.olderCommits.count > 1 {
                history.olderCommits.removeLast(history.olderCommits.count / 2)
                history.hasMoreOlder = false
                history.isCut = true
            } else if history.branchCommits.count > 1 {
                history.branchCommits.removeLast(history.branchCommits.count / 2)
            } else { return nil }
            history.unpushed.formIntersection((history.branchCommits + history.olderCommits).map(\.sha))
            return .history(history)
        case .changeset(var changeset):
            guard changeset.files.count > 1 else { return nil }
            let removed = changeset.files.count / 2
            changeset.files.removeLast(removed)
            changeset.omittedFiles += removed
            return .changeset(changeset)
        case .patch(let patch):
            guard patch.text.utf8.count > 1 else { return nil }
            // A character cut in half ends the last line, which readers of a truncated patch drop.
            return .patch(FilePatch(text: String(decoding: patch.text.utf8.prefix(patch.text.utf8.count / 2), as: UTF8.self), truncated: true))
        }
    }

    func version(encoded data: Data) throws -> String {
        var data = data
        // A set is written in no particular order, so equal histories can differ in their bytes.
        if case .history(var history) = self {
            let unpushed = history.unpushed.sorted()
            history.unpushed = []
            data = try RemoteJSON.encode(history) + Data(unpushed.joined(separator: " ").utf8)
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
