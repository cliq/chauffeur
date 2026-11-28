import SwiftUI
import ChauffeurRemoteProtocol
import ChauffeurRemoteClient

extension View {
    /// Asks for a new title for `session` and sends it to the Mac, reporting a refusal in a second alert.
    func renameSessionAlert(model: MobileAppModel, session: Binding<SessionSummary?>) -> some View {
        modifier(RenameSessionAlert(model: model, session: session))
    }
}

/// The alert shows `presented`, not `session`: the draft title is seeded first, so the alert never
/// appears with an empty field and its Rename button disabled.
private struct RenameSessionAlert: ViewModifier {
    var model: MobileAppModel
    @Binding var session: SessionSummary?
    @State private var presented: SessionSummary?
    @State private var title = ""
    @State private var failure: String?

    private var trimmed: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    func body(content: Content) -> some View {
        content
            .onChange(of: session?.id, initial: true) { _, _ in
                if let session { title = session.title }
                presented = session
            }
            .alert("Rename Session", isPresented: Binding(get: { presented != nil }, set: { if !$0 { presented = nil; session = nil } }), presenting: presented) { target in
                TextField("Title", text: $title)
                    .accessibilityIdentifier("rename-session.title")
                Button("Rename") { rename(target.id) }
                    .disabled(trimmed.isEmpty)
                Button("Cancel", role: .cancel) {}
            }
            .alert("Couldn't rename", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(failure ?? "")
            }
    }

    /// Compares with the inventory's current title, which the Mac may have changed while the alert was open.
    private func rename(_ sessionID: UUID) {
        let title = trimmed
        guard !title.isEmpty, title != model.session(sessionID)?.title else { return }
        Task {
            do { try await model.renameSession(sessionID, title: title) }
            catch { failure = (error as? RemoteClientError)?.userMessage ?? error.localizedDescription }
        }
    }
}
