import SwiftUI
import ChauffeurRemoteProtocol

/// How both apps' Changes views name and color a changed file.
extension ChangedFile {
    var statusLabel: String {
        if submodule != nil { return "submodule" }
        switch status {
        case .added: return untracked ? "untracked" : "added"
        case .modified: return "modified"
        case .deleted: return "deleted"
        case .renamed: return "renamed"
        case .conflicted: return "conflict"
        case .typeChanged: return "type"
        }
    }
    var statusLetter: String {
        if submodule != nil { return "S" }
        switch status { case .added: return "A"; case .modified: return "M"; case .deleted: return "D"; case .renamed: return "R"; case .conflicted: return "!"; case .typeChanged: return "T" }
    }
    /// Dark enough for the white letter on it in both appearances.
    var statusTint: Color {
        if submodule != nil { return .indigo }
        switch status {
        case .added: return Color(red: 0.12, green: 0.48, blue: 0.23)
        case .deleted, .conflicted: return Color(red: 0.7, green: 0.15, blue: 0.12)
        case .renamed: return .purple
        case .modified, .typeChanged: return Color(red: 0.04, green: 0.38, blue: 0.85)
        }
    }
}

extension ParsedDiff.LineKind {
    var background: Color {
        switch self {
        case .addition: .green.opacity(0.15)
        case .deletion: .red.opacity(0.15)
        case .hunk: .primary.opacity(0.04)
        case .context, .note: .clear
        }
    }
}
