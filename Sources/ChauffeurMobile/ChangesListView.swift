import SwiftUI
import ChauffeurRemoteProtocol

/// A checkout's uncommitted work, whole branch and commits, for reviewing what agents did in it.
struct ChangesListView: View {
    var model: MobileAppModel
    let review: WorktreeReview

    var body: some View {
        Group {
            if let history = review.history {
                list(history)
            } else if let error = review.historyError, model.isConnected {
                ContentUnavailableView("Changes unavailable", systemImage: "arrow.triangle.pull", description: Text(error))
            } else {
                ReviewPlaceholder(model: model, loading: "Loading changes…")
            }
        }
        .reviewTitle("Changes", subtitle: model.name(of: review))
        .keepsReviewCurrent(model) { await review.refreshHistory() }
    }

    private func list(_ history: WorktreeHistory) -> some View {
        List {
            ReviewStatusSection(model: model, error: review.historyError)
            if history.uncommittedFiles > 0 || !history.branchCommits.isEmpty {
                Section {
                    if history.uncommittedFiles > 0 {
                        summary("Uncommitted changes", history.uncommittedSummary, target: .uncommitted)
                            .accessibilityIdentifier("changes-uncommitted")
                    }
                    if history.mergeBase != nil, !history.branchCommits.isEmpty {
                        summary("All changes since \(history.baseBranch ?? "")", ChangesText.count(history.branchCommitCount, "commit"), target: .branch)
                            .accessibilityIdentifier("changes-branch")
                    }
                }
            }
            if history.baseBranch != nil {
                Section {
                    if history.branchCommits.isEmpty {
                        Text(history.uncommittedFiles > 0 ? "Nothing committed on this branch yet." : "No changes on this branch yet. Commits and edits appear here as they are made.")
                            .foregroundStyle(.secondary)
                    }
                    commits(history.branchCommits, history: history, dimmed: false)
                    if history.branchCommitCount > history.branchCommits.count {
                        Text("\(history.branchCommitCount - history.branchCommits.count) more commits aren’t listed.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } header: { Text("Commits on this branch").textCase(nil) }
            } else if history.head == nil {
                Section { Text("This repository has no commits yet.").foregroundStyle(.secondary) }
            }
            if !history.olderCommits.isEmpty {
                Section {
                    commits(history.olderCommits, history: history, dimmed: history.baseBranch != nil)
                    if review.canShowOlder {
                        Button {
                            Task { await review.showOlder() }
                        } label: {
                            HStack {
                                Text("Show Older Commits")
                                if review.isLoadingOlder { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(review.isLoadingOlder || !model.isConnected)
                        .accessibilityIdentifier("changes-older")
                    } else if history.hasMoreOlder || history.isCut == true {
                        Text("Earlier commits aren’t listed here.").font(.footnote).foregroundStyle(.secondary)
                    }
                } header: { Text(history.baseBranch.map { "Already in \($0)" } ?? "Commits").textCase(nil) }
            }
        }
        .refreshable { await review.refreshHistory() }
        .accessibilityIdentifier("changes-list")
    }

    private func summary(_ title: String, _ subtitle: String, target: WorktreeReview.Target) -> some View {
        NavigationLink(value: MobileRoute.changeset(review, target)) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.semibold)
                Text(subtitle).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func commits(_ commits: [CommitSummary], history: WorktreeHistory, dimmed: Bool) -> some View {
        ForEach(commits) { commit in
            NavigationLink(value: MobileRoute.changeset(review, .commit(sha: commit.sha))) {
                CommitRow(sha: commit.sha, subject: commit.subject, date: commit.authorDate, isPushed: history.isPushed(commit.sha), dimmed: dimmed)
            }
        }
    }
}

/// A commit's subject over its hash, time and push state.
struct CommitRow: View {
    let sha: String
    let subject: String
    let date: Date?
    /// `nil` when it isn't known.
    let isPushed: Bool?
    var dimmed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(subject)
                .foregroundStyle(dimmed ? .secondary : .primary)
                .lineLimit(3)
            Text("\(Text(sha.prefix(8)).font(.caption.monospaced()))\(when)\(pushState)")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .contextMenu {
            Button("Copy Commit Hash", systemImage: "number") { UIPasteboard.general.string = sha }
            Button("Copy Subject", systemImage: "doc.on.doc") { UIPasteboard.general.string = subject }
        }
        .accessibilityIdentifier("changes-commit-\(sha)")
    }

    private var when: String { date.map { " · " + Self.when($0) } ?? "" }

    private var pushState: Text {
        switch isPushed {
        case true?: Text(" · pushed")
        case false?: Text(" · \(Text("not pushed").foregroundStyle(.orange).fontWeight(.semibold))")
        case nil: Text("")
        }
    }

    /// The time for today's commits, otherwise the day.
    static func when(_ date: Date, calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

/// Shown while a review screen has nothing to show yet.
struct ReviewPlaceholder: View {
    var model: MobileAppModel
    let loading: String

    var body: some View {
        if model.isConnected {
            ProgressView(loading).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView("Not connected", systemImage: "wifi.slash", description: Text("Reconnect to your Mac to review these changes."))
        }
    }
}

/// Says when what is on screen may be out of date.
struct ReviewStatusSection: View {
    var model: MobileAppModel
    let error: String?

    var body: some View {
        if !model.isConnected {
            Section { Label("Disconnected · Last known changes", systemImage: "wifi.slash").font(.footnote) }
        } else if let error {
            Section { Text("Last known changes · \(error)").font(.footnote).foregroundStyle(.secondary) }
        }
    }
}

private struct KeepsReviewCurrent: ViewModifier {
    var model: MobileAppModel
    let refresh: @MainActor () async -> Void
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content.task(id: model.isConnected && scenePhase == .active) {
            guard model.isConnected, scenePhase == .active else { return }
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
            }
        }
    }
}

extension View {
    /// Refreshes while the screen is visible, the app is active and the Mac is connected.
    func keepsReviewCurrent(_ model: MobileAppModel, refresh: @escaping @MainActor () async -> Void) -> some View {
        modifier(KeepsReviewCurrent(model: model, refresh: refresh))
    }

    /// An inline title with the checkout or folder under it.
    func reviewTitle(_ title: String, subtitle: String) -> some View {
        navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(title).font(.headline).lineLimit(1).truncationMode(.middle)
                        if !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                }
            }
    }
}
