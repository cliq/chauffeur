import SwiftUI
import ChauffeurRemoteProtocol

/// One file's diff with long lines wrapped, and buttons to go through the changeset's files.
struct FileDiffScreen: View {
    var model: MobileAppModel
    let review: WorktreeReview
    let target: WorktreeReview.Target
    @State private var fileID: String
    /// Where the file was last listed, to go on from if it leaves the changeset.
    @State private var position = 0
    @State private var shown: (fileID: String, diff: ParsedDiff)?
    @State private var error: String?
    @State private var attempt = 0
    /// One digit of a line number.
    @ScaledMetric(relativeTo: .caption) private var digitWidth = 7.5

    init(model: MobileAppModel, review: WorktreeReview, target: WorktreeReview.Target, fileID: String) {
        self.model = model; self.review = review; self.target = target
        _fileID = State(initialValue: fileID)
    }

    /// Read again when the file's entry changes, which it does whenever the file is written.
    private struct DiffKey: Equatable {
        var file: ChangedFile?
        var connected: Bool
        var attempt: Int
    }

    var body: some View {
        let files = review.entry(target).changeset.map(ChangesetSection.files) ?? []
        let index = files.firstIndex { $0.id == fileID }
        let file = index.map { files[$0] }
        content(file)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .reviewTitle(file?.name ?? (fileID.split(separator: "\0").first.map { ($0 as NSString).lastPathComponent } ?? ""), subtitle: file?.place ?? model.name(of: review))
            .toolbar {
                ToolbarItemGroup(placement: .bottomBar) {
                    Button("Previous File", systemImage: "chevron.up") { show(files, (index ?? position) - 1) }
                        .disabled(files.isEmpty || (index ?? position) == 0)
                        .accessibilityIdentifier("diff-previous")
                    Spacer()
                    Text(index.map { "File \($0 + 1) of \(files.count)" } ?? "No longer listed")
                        .font(.footnote).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                        .accessibilityIdentifier("diff-position")
                    Spacer()
                    // The file after one that left the list has taken its place.
                    Button("Next File", systemImage: "chevron.down") { show(files, index.map { $0 + 1 } ?? position) }
                        .disabled((index.map { $0 + 1 } ?? position) >= files.count)
                        .accessibilityIdentifier("diff-next")
                }
            }
            .onChange(of: index, initial: true) { _, index in if let index { position = index } }
            .keepsReviewCurrent(model) {
                await review.refresh(target)
                // The file's entry can stay the same after a failed read, so nothing else asks again.
                if error != nil { attempt += 1 }
            }
            .task(id: DiffKey(file: file, connected: model.isConnected, attempt: attempt)) {
                guard let file, model.isConnected else { return }
                do {
                    let diff = try await review.diff(of: file)
                    guard !Task.isCancelled else { return }
                    if shown?.fileID != file.id || shown?.diff != diff { shown = (file.id, diff) }
                    error = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    self.error = WorktreeReview.message(error)
                }
            }
    }

    private func show(_ files: [ChangedFile], _ index: Int) {
        guard !files.isEmpty else { return }
        error = nil
        fileID = files[min(max(index, 0), files.count - 1)].id
    }

    @ViewBuilder
    private func content(_ file: ChangedFile?) -> some View {
        if let file {
            if let shown, shown.fileID == file.id {
                VStack(spacing: 0) {
                    // Above the lines rather than among them, to be seen from anywhere in the file.
                    if !model.isConnected { status("Disconnected · Last known diff") }
                    else if let error = error ?? review.entry(target).error ?? (target == .branch ? review.historyError : nil) { status("Last known diff · \(error)") }
                    diff(shown.diff, of: file)
                }
            } else if let error, model.isConnected {
                ContentUnavailableView {
                    Label("Can’t show this diff", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { self.error = nil; attempt += 1 }
                }
            } else {
                ReviewPlaceholder(model: model, loading: "Loading diff…")
            }
        } else if review.entry(target).changeset != nil {
            ContentUnavailableView("No longer changed", systemImage: "checkmark.circle", description: Text("This file has left the list since you opened it."))
        } else {
            ReviewPlaceholder(model: model, loading: "Loading diff…")
        }
    }

    private func diff(_ diff: ParsedDiff, of file: ChangedFile) -> some View {
        let last = diff.lines.reduce(0) { max($0, $1.new ?? 0) }
        let numberWidth = CGFloat(max(3, String(last).count)) * digitWidth
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if file.staged { note("Staged, then undone on disk. This is what is staged.") }
                if let mode = diff.modeChange { note("File mode \(mode)") }
                if diff.isBinary { note("Binary file. Its contents can’t be compared here.") }
                else if diff.lines.isEmpty { note(file.path.hasSuffix("/") ? "This folder is a separate Git repository." : "No lines changed.") }
                ForEach(diff.lines.indices, id: \.self) { DiffLineRow(line: diff.lines[$0], numberWidth: numberWidth) }
                if diff.truncated { note("This diff is too large to show in full.") }
            }
        }
        // Another file starts at its top.
        .id(file.id)
        .background(Color(.systemBackground))
        .accessibilityIdentifier("diff-lines")
    }

    private func status(_ text: String) -> some View {
        Text(text).font(.footnote).padding(10).frame(maxWidth: .infinity).background(Color.yellow.opacity(0.15), ignoresSafeAreaEdges: [])
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.vertical, 10)
    }
}

private struct DiffLineRow: View {
    let line: ParsedDiff.Line
    let numberWidth: CGFloat

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            // Removed lines have no number: they aren't in the file any more.
            Text(line.new.map(String.init) ?? "").foregroundStyle(.secondary).lineLimit(1)
                .frame(width: numberWidth, alignment: .trailing).padding(.leading, 6)
            Text(sign).foregroundStyle(.secondary).frame(width: 18)
            Text(line.text.isEmpty ? " " : line.text)
                .foregroundStyle(line.kind == .hunk || line.kind == .note ? .secondary : .primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 12)
        }
        .font(.caption.monospaced())
        .padding(.vertical, 1.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(line.kind.background)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    private var sign: String {
        switch line.kind { case .addition: "+"; case .deletion: "−"; case .hunk, .context, .note: "" }
    }

    private var spoken: String {
        switch line.kind {
        case .addition: "Added line \(line.new ?? 0): \(line.text)"
        case .deletion: "Removed: \(line.text)"
        case .context: "Line \(line.new ?? 0): \(line.text)"
        case .hunk, .note: line.text
        }
    }
}
