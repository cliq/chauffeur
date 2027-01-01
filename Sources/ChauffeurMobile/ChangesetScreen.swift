import SwiftUI
import ChauffeurRemoteProtocol

/// What one commit, the whole branch or the uncommitted work changed: its message, then its files,
/// with each changed submodule's commits and files in a section of their own.
struct ChangesetScreen: View {
    var model: MobileAppModel
    let review: WorktreeReview
    let target: WorktreeReview.Target

    var body: some View {
        let entry = review.entry(target)
        Group {
            if let changeset = entry.changeset {
                list(changeset, error: entry.error ?? (target == .branch ? review.historyError : nil))
            } else if let error = entry.error, model.isConnected {
                ContentUnavailableView {
                    Label("Can’t show these changes", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { Task { await review.refresh(target, force: true) } }
                }
            } else {
                ReviewPlaceholder(model: model, loading: "Loading changes…")
            }
        }
        .reviewTitle(title, subtitle: subtitle)
        .keepsReviewCurrent(model) { await review.refresh(target) }
    }

    private var title: String {
        switch target {
        case .uncommitted: "Uncommitted"
        case .branch: "All changes"
        case .commit(let sha, _): String(sha.prefix(8))
        }
    }

    private var subtitle: String {
        if case .commit(_, let repository?) = target { return "Submodule \(repository)" }
        return model.name(of: review)
    }

    private func list(_ changeset: Changeset, error: String?) -> some View {
        List {
            ReviewStatusSection(model: model, error: error)
            Section { header(changeset).listRowBackground(Color.clear).listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4)) }
            ForEach(ChangesetSection.sections(changeset)) { section in
                if let entry = section.submodule, let change = entry.submodule {
                    Section {
                        submodule(entry, change)
                        ForEach(section.files, content: fileRow)
                    } header: { Text("Submodule \(entry.path)").textCase(nil) }
                } else {
                    Section {
                        ForEach(section.files, content: fileRow)
                    } header: { Text(ChangesText.count(section.files.count + changeset.omittedFiles, "changed file")).textCase(nil) }
                }
            }
            if changeset.omittedFiles > 0 {
                Section { Text("\(ChangesText.count(changeset.omittedFiles, "file")) not listed. Review them on the Mac.").font(.footnote).foregroundStyle(.secondary) }
            } else if changeset.files.isEmpty {
                Section { Text(target == .uncommitted ? "Nothing left to commit." : "No files changed.").foregroundStyle(.secondary) }
            }
        }
        .refreshable { await review.refresh(target, force: true) }
        .accessibilityIdentifier("changeset-list")
    }

    private func header(_ changeset: Changeset) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(heading(changeset)).font(.title3.bold())
            if let body = changeset.body, !body.isEmpty { Text(body).font(.subheadline) }
            Text(details(changeset)).font(.footnote).foregroundStyle(.secondary)
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func heading(_ changeset: Changeset) -> String {
        switch target {
        case .uncommitted: "Uncommitted changes"
        case .branch: "All changes since \(review.history?.baseBranch ?? "the base branch")"
        case .commit(let sha, _): changeset.commit?.subject ?? String(sha.prefix(8))
        }
    }

    private func details(_ changeset: Changeset) -> String {
        switch target {
        case .uncommitted: return "Staged, unstaged and untracked files"
        case .branch:
            let uncommitted = (review.history?.uncommittedFiles ?? 0) > 0
            return ChangesText.count(review.history?.branchCommitCount ?? 0, "commit") + (uncommitted ? ". Uncommitted changes are left out." : "")
        case .commit(let sha, let repository):
            guard let commit = changeset.commit else { return "" }
            let unpushed = repository == nil ? review.history?.unpushed.contains(sha) == true : review.isUnpushed(sha, inSubmodule: repository ?? "")
            return [commit.author, Self.dateFormatter.string(from: commit.authorDate), unpushed ? "not pushed" : nil].compactMap { $0 }.joined(separator: " · ")
        }
    }

    /// Says “Today” and “Yesterday” where it can.
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    @ViewBuilder
    private func submodule(_ entry: ChangedFile, _ change: SubmoduleChange) -> some View {
        Text(entry.submoduleSummary).font(.footnote).foregroundStyle(.secondary)
        if let note = entry.submoduleNote { Text(note).font(.footnote).foregroundStyle(.secondary) }
        ForEach(change.commits) { commit in
            NavigationLink(value: MobileRoute.changeset(review, .commit(sha: commit.sha, repository: entry.path))) {
                CommitRow(sha: commit.sha, subject: commit.subject, date: commit.date, isPushed: commit.unpushed.map { !$0 })
            }
        }
        if change.commitCount > change.commits.count {
            Text("\(change.commitCount - change.commits.count) older commits aren’t listed.").font(.footnote).foregroundStyle(.secondary)
        }
        if let reason = change.unavailable { Text(reason).font(.footnote).foregroundStyle(.secondary) }
    }

    private func fileRow(_ file: ChangedFile) -> some View {
        NavigationLink(value: MobileRoute.fileDiff(review, target, fileID: file.id)) {
            HStack(spacing: 12) {
                Text(file.statusLetter)
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .frame(minWidth: 22, minHeight: 22)
                    .background(file.statusTint, in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityLabel(file.statusLabel)
                VStack(alignment: .leading, spacing: 1) {
                    Text(file.name)
                    if let place = file.place { Text(place).font(.footnote).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 4)
                if let additions = file.additions, let deletions = file.deletions {
                    Text("+\(additions) −\(deletions)")
                        .font(.footnote).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                        .accessibilityLabel("\(ChangesText.count(additions, "addition")), \(ChangesText.count(deletions, "deletion"))")
                }
            }
        }
        .contextMenu {
            Button("Copy Path", systemImage: "doc.on.doc") { UIPasteboard.general.string = file.path }
        }
        .accessibilityIdentifier("changeset-file-\(file.path)")
    }
}

extension ChangedFile {
    /// The last part of the path; an untracked repository's folder keeps its slash.
    var name: String {
        let folder = path.hasSuffix("/")
        return ((path as NSString).lastPathComponent) + (folder ? "/" : "")
    }
    /// The folder it is in, and what it was called before a rename.
    var place: String? {
        let folder = (path as NSString).deletingLastPathComponent
        let parts = [folder.isEmpty ? nil : folder, oldPath.map { "was \($0)" }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
