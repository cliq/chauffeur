import SwiftUI
import ChauffeurCore

/// Confirms deleting every finished worktree of a repository at once. Their
/// checkouts are already gone and their branches are kept, so the only things
/// lost are finished session history and notes, which the sheet counts and lists.
struct FinishedWorktreesDeletionSheet: View {
    let rows: [CheckoutRow]
    let confirm: () -> Void
    let cancel: () -> Void

    private var sessionCount: Int { rows.reduce(0) { $0 + $1.sessions.count } }
    private var noteCount: Int { rows.filter { $0.note != nil }.count }
    private var footnote: String {
        var parts = ["\(sessionCount) finished session\(sessionCount == 1 ? "" : "s") and \(sessionCount == 1 ? "its" : "their") terminal history are deleted"]
        if noteCount > 0 { parts.append("\(noteCount) note\(noteCount == 1 ? " is" : "s are") deleted too") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Delete \(rows.count) finished worktree\(rows.count == 1 ? "" : "s")?").font(.title3).fontWeight(.semibold)
            VStack(alignment: .leading, spacing: 8) {
                Label { Text("Safe to delete").fontWeight(.semibold) } icon: { Image(systemName: "checkmark.circle.fill") }
                    .foregroundStyle(Color.green)
                Text(rows.count == 1 ? "Its checkout is already gone" : "Their checkouts are already gone").padding(.leading, 26)
                Text(rows.count == 1 ? "Its branch is kept" : "Their branches are kept").padding(.leading, 26)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(rows) { row in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.title).fontWeight(.medium)
                            Text(details(row)).font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(row.note?.text ?? row.path)
                    }
                }.padding(10)
            }
            .frame(height: min(CGFloat(rows.count) * 42 + 20, 260))
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            .accessibilityIdentifier("finishedWorktreesDeletion.list")
            Text(footnote).font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { cancel() }.keyboardShortcut(.cancelAction)
                Button("Delete \(rows.count) Worktree\(rows.count == 1 ? "" : "s")", role: .destructive) { confirm() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("finishedWorktreesDeletion.confirm")
            }
        }
        .padding(20)
        .frame(width: 460)
        // Keeps the list and confirm button identifiable inside the identified sheet.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("finishedWorktreesDeletion.sheet")
    }

    private func details(_ row: CheckoutRow) -> String {
        var parts = [row.sessions.isEmpty ? "No sessions" : "\(row.sessions.count) finished session\(row.sessions.count == 1 ? "" : "s")"]
        if row.note != nil { parts.append("Has a note") }
        return parts.joined(separator: " · ")
    }
}
