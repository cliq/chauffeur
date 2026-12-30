import SwiftUI
import ChauffeurRemoteClient
import ChauffeurRemoteProtocol

@main
struct ChauffeurMobileApp: App {
    @State private var model = Self.makeModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                model.handleBackground()
            case .active:
                Task { await model.handleForeground() }
            case .inactive:
                break
            @unknown default:
                break
            }
        }
    }
}

extension ChauffeurMobileApp {
    static func makeModel() -> MobileAppModel {
        #if DEBUG
        // Opens on the preview inventory, for checking layouts on a simulator without
        // pairing; `--preview-location` continues to the new-session project step.
        if CommandLine.arguments.contains("--preview-fixture") {
            let model = MobileAppModel.preview()
            if CommandLine.arguments.contains("--preview-location") { model.path.append(.newSession) }
            if CommandLine.arguments.contains("--preview-worktree-removal") { model.addPreviewWorktreeRemovalRequest() }
            return model
        }
        #endif
        return MobileAppModel(makeTerminalAdapter: MobileAppModel.defaultTerminalAdapterFactory())
    }
}

struct RootView: View {
    @Bindable var model: MobileAppModel
    @State private var worktreeRemovals = WorktreeRemovalPrompt()

    var body: some View {
        NavigationStack(path: $model.path) {
            ConnectView(model: model)
                .navigationDestination(for: MobileRoute.self) { route in
                    switch route {
                    case .sessions:
                        SessionsView(model: model)
                    case .terminal:
                        SessionTerminalView(model: model)
                    case .progress(let sessionID):
                        SessionProgressView(model: model, sessionID: sessionID)
                    case .documents(let sessionID):
                        SessionDocumentsView(model: model, sessionID: sessionID)
                    case .document(let sessionID, let path):
                        if DocumentKind(path: path) == .image {
                            ImageDocumentView(model: model, sessionID: sessionID, path: path)
                        } else {
                            DocumentReaderView(model: model, sessionID: sessionID, path: path)
                        }
                    case .changes(let review):
                        ChangesListView(model: model, review: review)
                    case .changeset(let review, let target):
                        ChangesetScreen(model: model, review: review, target: target)
                    case .fileDiff(let review, let target, let fileID):
                        FileDiffScreen(model: model, review: review, target: target, fileID: fileID)
                    case .pluginView(let sessionID, let view):
                        PluginImageView(model: model, sessionID: sessionID, view: view)
                    case .networkLog:
                        NetworkLogView(model: model)
                    case .newSession:
                        ProjectPickerView(model: model)
                    case .repository(let projectID):
                        RepositoryPickerView(model: model, projectID: projectID)
                            .suspendedProjectGate(model: model, projectID: projectID)
                    case .checkout(let projectID, let folderID):
                        CheckoutPickerView(model: model, projectID: projectID, folderID: folderID)
                            .suspendedProjectGate(model: model, projectID: projectID)
                    case .newWorktree(let projectID, let folderID, let baseRef):
                        NewWorktreeView(model: model, projectID: projectID, folderID: folderID, initialBaseRef: baseRef)
                            .suspendedProjectGate(model: model, projectID: projectID)
                    case .launch(let location, let prefill):
                        LaunchView(model: model, location: location, prefill: prefill)
                            .suspendedProjectGate(model: model, projectID: location.projectID)
                    case .restoreProject(let projectID):
                        RestoreProjectView(model: model, projectID: projectID)
                    }
                }
        }
        // Session links (`chauffeur://session/<project>/<session>`) from other apps.
        .onOpenURL { model.openSessionURL($0) }
        .onChange(of: model.worktreeRemovalRequests, initial: true) { _, requests in
            worktreeRemovals.update(requests, model: model)
        }
    }
}

#Preview("Connected") {
    RootView(model: .preview())
}

#Preview("First launch") {
    RootView(model: MobileAppModel(
        credentials: InMemoryCredentialStore(),
        makeJournal: { _ in InMemoryOperationJournal() },
        defaults: nil,
        makeTerminalAdapter: MobileAppModel.defaultTerminalAdapterFactory(arguments: ["--fake-terminal"])
    ))
}
