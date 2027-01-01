import SwiftUI
import ChauffeurCore
import ChauffeurRemoteProtocol

/// A checkout's commits beside the selected one's changes, for reviewing what agents did in it.
struct WorktreeChangesView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var changes: WorktreeChangesModel
    let row: CheckoutRow
    let isWindowVisible: () -> Bool
    @AppStorage("changesCommitListWidth") private var listWidth = 420.0
    @State private var widthBeforeDrag: Double?

    var body: some View {
        // `HSplitView` ignores ideal widths, so it cannot open at a useful size or keep the one the user chose.
        GeometryReader { proxy in
            let limit = max(250, min(700, proxy.size.width - 340)), width = min(max(listWidth, 250), limit)
            HStack(spacing: 0) {
                CommitListView(changes: changes, row: row, isNarrow: width < 360).frame(width: width)
                Divider()
                ChangesetView(changes: changes, row: row).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .overlay(alignment: .leading) {
                Color.clear.frame(width: 9).contentShape(Rectangle()).pointerStyle(.columnResize)
                    .offset(x: width - 4)
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { drag in
                        let start = widthBeforeDrag ?? width
                        widthBeforeDrag = start
                        listWidth = min(max(start + drag.translation.width, 250), limit)
                    }.onEnded { _ in widthBeforeDrag = nil })
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
        // The inventory reports commits and the first edit; polling catches the edits after it.
        .task(id: "\(row.unmergedCommits ?? -1) \(row.isDirty) \(row.branch) \(row.baseBranch ?? "") \(model.online)") {
            changes.call = { [model] in try await model.call($0, $1, responseTimeout: 60) }
            while !Task.isCancelled {
                if model.online, isWindowVisible() { await changes.refresh() }
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }
}

// MARK: Commits

private struct CommitListView: View {
    @ObservedObject var changes: WorktreeChangesModel
    let row: CheckoutRow
    /// Leaves room for commit subjects by showing push marks without their words.
    let isNarrow: Bool
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(row.title).fontWeight(.medium).lineLimit(1)
                if let base = changes.history?.baseBranch { Text("› \(base)").foregroundStyle(.secondary).lineLimit(1) }
                Spacer()
                if let count = changes.history?.branchCommitCount, changes.history?.baseBranch != nil {
                    Text(WorktreeChangesModel.count(count, "commit")).font(.caption).foregroundStyle(.secondary).fixedSize()
                }
                if let count = changes.history?.unpushedCount {
                    Text(count > 0 ? "\(count) not pushed" : "All pushed").font(.caption).foregroundStyle(count > 0 ? ChangesPalette.unpushed : .secondary)
                        .fixedSize().accessibilityIdentifier("changes.unpushedCount")
                }
            }.padding(.horizontal, 14).frame(height: 36)
            Divider()
            if let history = changes.history { list(history) }
            else if let error = changes.historyError {
                ContentUnavailableView("Can’t read this checkout’s commits", systemImage: "exclamationmark.triangle", description: Text(error))
            } else { ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
    }
    private func list(_ history: WorktreeHistory) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let error = changes.historyError { Text(error).font(.caption).foregroundStyle(.orange).padding(8) }
                    if history.uncommittedFiles > 0 {
                        summaryRow(.uncommitted, "Uncommitted changes", history.uncommittedSummary, "pencil")
                    }
                    if changes.showsBranch {
                        summaryRow(.branch, "All changes since \(history.baseBranch ?? "")", WorktreeChangesModel.count(history.branchCommitCount, "commit"), "square.stack.3d.up")
                    }
                    if history.baseBranch != nil {
                        if history.branchCommits.isEmpty {
                            Text(history.uncommittedFiles > 0 ? "Nothing committed on this branch yet." : "No changes on this branch yet. Commits and edits appear here as they are made.")
                                .foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 14)
                        } else {
                            header("Commits on this branch")
                            ForEach(history.branchCommits) { commit in
                                commitRow(commit, history: history, first: commit.id == history.branchCommits.first?.id, older: false)
                            }
                            if history.branchCommitCount > history.branchCommits.count {
                                Text("\(history.branchCommitCount - history.branchCommits.count) more commits aren’t listed.").font(.caption).foregroundStyle(.secondary).padding(10)
                            }
                        }
                        if !history.olderCommits.isEmpty { header("Already in \(history.baseBranch ?? "")") }
                    } else if history.head == nil {
                        Text("This repository has no commits yet.").foregroundStyle(.secondary).padding(10)
                    }
                    ForEach(Array(history.olderCommits.enumerated()), id: \.element.id) { index, commit in
                        if history.baseBranch == nil, index == 0 || month(commit) != month(history.olderCommits[index - 1]) { header(month(commit)) }
                        commitRow(commit, history: history, first: index == 0 && history.baseBranch == nil, older: history.baseBranch != nil)
                    }
                    if history.hasMoreOlder {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(10)
                            .id(history.olderCommits.count)
                            .onAppear { changes.loadMoreOlder() }
                    }
                }.padding(8)
            }
            .focusable().focusEffectDisabled().focused($focused)
            .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                guard press.modifiers.isDisjoint(with: [.command, .option, .control]) else { return .ignored }
                changes.move(press.key == .downArrow ? 1 : -1)
                if let selection = changes.selection { proxy.scrollTo(selection) }
                return .handled
            }
            .onAppear { focused = true }
            .accessibilityIdentifier("changes.commits")
        }
    }
    private func month(_ commit: CommitSummary) -> String { commit.committerDate.formatted(.dateTime.month(.wide).year()) }
    private func header(_ title: String) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.caption).fontWeight(.semibold).foregroundStyle(.secondary).lineLimit(1)
            VStack { Divider() }
        }.padding(.horizontal, 8).padding(.top, 12).padding(.bottom, 6).accessibilityAddTraits(.isHeader)
    }
    private func selectable(_ selection: WorktreeChangesModel.Selection, @ViewBuilder label: () -> some View) -> some View {
        let selected = changes.selection?.listed == selection
        return Button { changes.select(selection); focused = true } label: {
            label().frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .background(selected ? Color.primary.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .id(selection)
    }
    private func summaryRow(_ selection: WorktreeChangesModel.Selection, _ title: String, _ subtitle: String, _ image: String) -> some View {
        selectable(selection) {
            HStack(spacing: 10) {
                Image(systemName: image).frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).fontWeight(.semibold).lineLimit(1)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }.padding(.horizontal, 10).padding(.vertical, 8)
        }.accessibilityIdentifier(selection == .branch ? "changes.branch" : "changes.uncommitted")
    }
    private func commitRow(_ commit: CommitSummary, history: WorktreeHistory, first: Bool, older: Bool) -> some View {
        selectable(.commit(commit.sha)) {
            HStack(spacing: 8) {
                CommitRail(color: older ? .secondary.opacity(0.5) : .accentColor, first: first)
                AuthorBadge(name: commit.author, size: 30)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(commit.author).lineLimit(1).foregroundStyle(.secondary)
                        ForEach(commit.refs, id: \.self) { RefBadge(ref: $0).layoutPriority($0.kind == .head ? 2 : 1) }
                        Spacer(minLength: 4)
                        Text(commit.authorDate.formatted(date: .numeric, time: .omitted)).foregroundStyle(.secondary).fixedSize()
                    }.font(.caption)
                    HStack(spacing: 7) {
                        Text(commit.shortSHA).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).fixedSize()
                        Text(commit.subject).lineLimit(1).foregroundStyle(older ? .secondary : .primary)
                        Spacer(minLength: 0)
                        PushBadge(isPushed: history.isPushed(commit.sha), isCompact: isNarrow)
                    }
                }
            }.padding(.trailing, 8).padding(.leading, 6).frame(height: 50)
        }
        .help(commit.subject)
        .accessibilityIdentifier("changes.commit.\(commit.sha)")
        .contextMenu {
            Button("Copy Commit Hash") { copyToPasteboard(commit.sha) }
            Button("Copy Subject") { copyToPasteboard(commit.subject) }
        }
    }
}

private struct CommitRail: View {
    let color: Color
    let first: Bool
    var body: some View {
        ZStack {
            Rectangle().fill(color).frame(width: 2).padding(.top, first ? 25 : 0)
            Circle().fill(Color(nsColor: .textBackgroundColor)).overlay(Circle().stroke(color, lineWidth: 2)).frame(width: 8, height: 8)
        }.frame(width: 12).accessibilityHidden(true)
    }
}

private struct AuthorBadge: View {
    let name: String
    let size: CGFloat
    var body: some View {
        // Initials only: fetching a picture would send the author's address to another service.
        Text(CommitSummary.initials(name)).font(.system(size: size * 0.38, weight: .medium)).foregroundStyle(.secondary)
            .frame(width: size, height: size).background(.quaternary, in: Circle()).accessibilityHidden(true)
    }
}

/// Says whether a remote branch holds a commit, or nothing when that isn't known.
private struct PushBadge: View {
    let isPushed: Bool?
    var isCompact = false
    var body: some View {
        switch isPushed {
        case false?:
            HStack(spacing: 3) {
                Image(systemName: "arrow.up")
                if !isCompact { Text("Not pushed") }
            }.font(.caption2.weight(.semibold)).foregroundStyle(ChangesPalette.unpushed)
                .padding(.horizontal, 5).padding(.vertical, 1).overlay(RoundedRectangle(cornerRadius: 4).stroke(ChangesPalette.unpushed.opacity(0.6))).fixedSize()
                .help("Not pushed: no remote branch has this commit").accessibilityElement(children: .ignore).accessibilityLabel("Not pushed")
        case true?:
            Image(systemName: "checkmark.icloud").font(.caption2).foregroundStyle(.secondary).help("Pushed").accessibilityLabel("Pushed")
        case nil: EmptyView()
        }
    }
}

private struct RefBadge: View {
    let ref: CommitSummary.Ref
    var body: some View {
        Text(ref.name).font(.caption2).lineLimit(1).padding(.horizontal, 5).padding(.vertical, 1)
            .foregroundStyle(ref.kind == .tag ? .black : .white)
            .background(color, in: RoundedRectangle(cornerRadius: 4))
            .help(ref.name)
    }
    private var color: Color {
        switch ref.kind {
        case .head, .branch: ChangesPalette.accent
        case .remote: Color(nsColor: .systemGray)
        case .tag: .yellow
        }
    }
}

private enum ChangesPalette {
    /// The light accent in both appearances: white text on the dark one is too faint.
    static let accent = Color(red: 0.714, green: 0.357, blue: 0.173)
    /// Text on the list's background, so it follows the appearance.
    static let unpushed = Color.accentColor
}

@MainActor private func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

// MARK: Changeset

private struct ChangesetView: View {
    @ObservedObject var changes: WorktreeChangesModel
    let row: CheckoutRow

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if case .submoduleCommit(_, let repository, let from) = changes.selection {
                    Button { changes.select(from) } label: { Label("Back", systemImage: "chevron.left") }.controlSize(.small).accessibilityIdentifier("changes.back")
                    Text(repository).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Text(title).font(isCommit ? .system(.body, design: .monospaced) : .body).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
            }.padding(.horizontal, 16).frame(height: 36)
            Divider()
            if let changeset = changes.changeset {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if let error = changes.changesetError { Text(error).font(.caption).foregroundStyle(.orange).padding(12) }
                        details(changeset)
                        Divider()
                        if let commit = changeset.commit { message(commit, body: changeset.body ?? "") }
                        filesHeader(changeset)
                        Divider()
                        ForEach(changes.rows) { ChangesetRow(changes: changes, row: $0, root: row.path) }
                        if changeset.omittedFiles > 0 { Text("\(changeset.omittedFiles) more files aren’t listed.").font(.caption).foregroundStyle(.secondary).padding(16) }
                    }
                }
                // Another changeset starts at its top.
                .id(changes.selection)
                .accessibilityIdentifier("changes.changeset")
            } else if let error = changes.changesetError {
                ContentUnavailableView {
                    Label("Can’t show these changes", systemImage: "exclamationmark.triangle")
                } description: { Text(error) } actions: { Button("Try Again") { changes.retryChangeset() } }
            } else if changes.selection != nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { Color.clear }
        }
    }
    private var isCommit: Bool {
        switch changes.selection { case .commit, .submoduleCommit: true; default: false }
    }
    private var title: String {
        switch changes.selection {
        case .uncommitted: "Uncommitted changes"
        case .branch: "All changes since \(changes.history?.baseBranch ?? "")"
        case .commit(let sha), .submoduleCommit(let sha, _, _): String(sha.prefix(8))
        case nil: ""
        }
    }
    @ViewBuilder private func details(_ changeset: Changeset) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                if let commit = changeset.commit {
                    field("Author", "\(commit.author) <\(commit.authorEmail)>")
                    field("Author Date", commit.authorDate.formatted(date: .long, time: .standard))
                    field("Committer", "\(commit.committer) <\(commit.committerEmail)>")
                    field("Committer Date", commit.committerDate.formatted(date: .long, time: .standard))
                    if !commit.refs.isEmpty {
                        HStack(spacing: 9) { label("Refs"); HStack(spacing: 4) { ForEach(commit.refs, id: \.self) { RefBadge(ref: $0) } } }
                    }
                    field("Commit Hash", commit.sha)
                    if !commit.parents.isEmpty { ForEach(commit.parents, id: \.self) { field("Parent Hash", $0) } }
                    field("Tree Hash", commit.tree)
                } else if case .branch = changes.selection, let history = changes.history {
                    field("Branch", row.title)
                    field("Base", "\(history.baseBranch ?? "") at \(history.mergeBase?.prefix(8) ?? "")")
                    field("Commits", String(history.branchCommitCount))
                    if history.uncommittedFiles > 0 { field("Left out", "Uncommitted changes") }
                } else {
                    field("Branch", row.title)
                    field("Compared with", changes.history?.head.map { "\($0.prefix(8)) (HEAD)" } ?? "Nothing committed yet")
                    field("Includes", "Staged, unstaged and untracked files")
                }
            }.font(.caption).textSelection(.enabled)
            Spacer(minLength: 12)
            if let commit = changeset.commit { AuthorBadge(name: commit.author, size: 60) }
        }.padding(.horizontal, 16).padding(.vertical, 12)
    }
    private func label(_ text: String) -> some View { Text(text).foregroundStyle(.secondary).lineLimit(1).frame(width: 92, alignment: .trailing) }
    private func field(_ name: String, _ value: String) -> some View {
        // Selectable text hyphenates a hash that does not fit, so each value keeps to one line.
        HStack(spacing: 9) { label(name); Text(value).lineLimit(1).truncationMode(.middle).help(value) }
    }
    private func message(_ commit: CommitSummary, body: String) -> some View {
        Text(body.isEmpty ? commit.subject : commit.subject + "\n\n" + body)
            .lineSpacing(3).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 760, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 16)
    }
    private func filesHeader(_ changeset: Changeset) -> some View {
        HStack {
            Button(changes.allExpanded ? "Collapse All" : "Expand All") { changes.toggleAll() }.buttonStyle(.plain).disabled(changeset.files.isEmpty).accessibilityIdentifier("changes.expandAll")
            Spacer()
            let files = changeset.files.filter { $0.submodule == nil }.count + changeset.omittedFiles, modules = changeset.files.filter { $0.submodule != nil }.count
            Text(changeset.files.isEmpty ? "No files changed" : "Showing \(WorktreeChangesModel.count(files, "changed file"))\(modules > 0 ? " and \(WorktreeChangesModel.count(modules, "submodule"))" : "") with \(WorktreeChangesModel.count(changeset.additions, "addition")) and \(WorktreeChangesModel.count(changeset.deletions, "deletion"))")
        }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.vertical, 8)
    }
}

private struct ChangesetRow: View {
    @ObservedObject var changes: WorktreeChangesModel
    let row: WorktreeChangesModel.Row
    let root: String

    var body: some View {
        switch row.content {
        case .file(let file): fileRow(file)
        case .summary(let text):
            Text(text).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.vertical, 9)
        case .message(let text):
            Text(text).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.vertical, 6)
        case .loading(let file):
            ProgressView().controlSize(.small).padding(12).onAppear { changes.loadDiff(file) }
        case .submoduleCommit(let commit, let repository):
            Button {
                if let selection = changes.selection { changes.select(.submoduleCommit(sha: commit.sha, repository: repository, from: selection)) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "circle").font(.system(size: 7, weight: .bold)).foregroundStyle(Color.accentColor)
                    Text(commit.sha.prefix(8)).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                    Text(commit.subject).lineLimit(1)
                    Spacer()
                    Text(commit.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    PushBadge(isPushed: commit.unpushed.map { !$0 })
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                }.padding(.horizontal, 16).padding(.vertical, 5).contentShape(Rectangle())
            }.buttonStyle(.plain).help("Show only this submodule commit").accessibilityIdentifier("changes.submoduleCommit.\(commit.sha)")
        case .line(let line): lineRow(line)
        }
    }
    private func fileRow(_ file: ChangedFile) -> some View {
        let open = changes.expanded.contains(file.id), focused = changes.focusedFile == file.id
        return Button { changes.toggle(file) } label: {
            HStack(spacing: 8) {
                Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption2.bold()).frame(width: 10)
                Text(file.statusLabel).frame(width: 66, alignment: .trailing)
                Text(file.statusLetter).font(.caption2.bold()).foregroundStyle(.white).frame(width: 17, height: 17)
                    .background(file.statusTint, in: RoundedRectangle(cornerRadius: 4)).accessibilityHidden(true)
                Text(file.oldPath.map { "\($0) → \(file.path)" } ?? file.path).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                if let additions = file.additions, let deletions = file.deletions { Text("+\(additions) −\(deletions)").monospacedDigit().fixedSize() }
            }.font(.caption).foregroundStyle(focused ? .white : .primary)
                .padding(.leading, file.repository == nil ? 16 : 32).padding(.trailing, 16).frame(height: 30)
                .background(focused ? ChangesPalette.accent : .clear)
                .overlay(alignment: .bottom) { Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1) }
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help(file.path)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("changes.file.\(file.path)")
            .contextMenu {
                Button("Copy Path") { copyToPasteboard(file.path) }
                Button("Reveal in Finder") { FilePanels.reveal(root + "/" + file.path) }.disabled(!FileManager.default.fileExists(atPath: root + "/" + file.path))
            }
    }
    private func lineRow(_ line: ParsedDiff.Line) -> some View {
        HStack(alignment: .top, spacing: 0) {
            number(line.old, sign: line.kind == .deletion ? "−" : "")
            number(line.new, sign: line.kind == .addition ? "+" : "")
            Text(line.text.isEmpty ? " " : line.text).textSelection(.enabled)
                .foregroundStyle(line.kind == .hunk || line.kind == .note ? .secondary : .primary)
                .fixedSize(horizontal: false, vertical: true).padding(.leading, 7).padding(.trailing, 12).padding(.vertical, 1)
            Spacer(minLength: 0)
        }.font(.system(size: 11.5, design: .monospaced)).background(line.kind.background)
    }
    private func number(_ value: Int?, sign: String) -> some View {
        Text(value.map { sign + String($0) } ?? "").foregroundStyle(.secondary).lineLimit(1).fixedSize()
            .frame(width: 50, alignment: .trailing).padding(.trailing, 7).padding(.vertical, 1)
            .frame(maxHeight: .infinity, alignment: .top).overlay(alignment: .trailing) { Divider() }
    }
}
