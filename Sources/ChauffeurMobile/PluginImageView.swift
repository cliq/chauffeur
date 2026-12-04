import SwiftUI
import ChauffeurRemoteProtocol
import ChauffeurRemoteClient

/// A plugin's image view, such as a console screen the Mac captures. Shows the latest image with
/// Refresh; Auto-refresh (off by default, to spare a VPN link) fetches again at the plugin's interval.
struct PluginImageView: View {
    var model: MobileAppModel
    let sessionID: UUID
    let view: PluginViewSummary
    @Environment(\.scenePhase) private var scenePhase
    @State private var loaded: Loaded?
    @State private var error: String?
    @State private var loading = false
    @State private var autoRefresh: Bool

    static let defaultRefreshSeconds = 3

    private struct Loaded {
        var image: UIImage
        var data: Data
        var contentType: String
        var pixelSize: CGSize?
        /// When the phone received it: the Mac's clock may differ.
        var fetchedAt: Date
    }

    init(model: MobileAppModel, sessionID: UUID, view: PluginViewSummary) {
        self.model = model
        self.sessionID = sessionID
        self.view = view
        _autoRefresh = State(initialValue: UserDefaults.standard.bool(forKey: Self.autoRefreshKey(view)))
    }

    private var interval: Int { view.refreshSeconds ?? Self.defaultRefreshSeconds }

    var body: some View {
        VStack(spacing: 0) {
            if !model.isConnected {
                Label("Disconnected · Last image", systemImage: "wifi.slash")
                    .font(.caption).padding().frame(maxWidth: .infinity)
                    .background(.yellow.opacity(0.15))
            } else if let error, loaded != nil {
                Text("Last image · \(error)").font(.caption).padding().foregroundStyle(.secondary)
            }
            if let loaded {
                ImagePreviewView(image: loaded.image)
                    .ignoresSafeArea(edges: .bottom)
                    .accessibilityIdentifier("plugin-image")
                    .accessibilityLabel(view.title)
            } else if let error {
                ContentUnavailableView {
                    Label("Image unavailable", systemImage: "photo")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { Task { await refresh() } }.disabled(!model.isConnected)
                }
            } else if model.isConnected {
                ProgressView("Loading \(view.title)…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("Not connected", systemImage: "wifi.slash", description: Text("Reconnect to your Mac to see this view."))
            }
        }
        .navigationTitle(view.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let loaded {
                ToolbarItem(placement: .bottomBar) {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(details(loaded, now: context.date)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .accessibilityIdentifier("plugin-image-details")
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
                    .disabled(!model.isConnected || loading)
                    .accessibilityIdentifier("plugin-image-refresh")
                Menu("More", systemImage: "ellipsis.circle") {
                    Toggle(isOn: $autoRefresh) {
                        Label("Auto-refresh every \(interval) s", systemImage: "timer")
                    }
                    .accessibilityIdentifier("plugin-image-auto-refresh")
                    if let loaded {
                        ShareLink(item: Image(uiImage: loaded.image), preview: SharePreview(view.title, image: Image(uiImage: loaded.image))) {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                        Button("Copy Image", systemImage: "photo.on.rectangle") { UIPasteboard.general.image = loaded.image }
                    }
                }
            }
        }
        .onChange(of: autoRefresh) { _, on in UserDefaults.standard.set(on, forKey: Self.autoRefreshKey(view)) }
        .task(id: TaskKey(active: model.isConnected && scenePhase == .active, autoRefresh: autoRefresh)) {
            guard model.isConnected, scenePhase == .active else { return }
            // The first image on opening; later ones only on Refresh unless auto-refresh is on.
            if loaded == nil || autoRefresh { await refresh() }
            while autoRefresh, !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                await refresh()
            }
        }
    }

    private struct TaskKey: Equatable {
        var active: Bool
        var autoRefresh: Bool
    }

    private func details(_ loaded: Loaded, now: Date) -> String {
        var parts = ["Updated \(Self.age(of: loaded.fetchedAt, now: now))"]
        if let size = loaded.pixelSize { parts.append("\(Int(size.width)) × \(Int(size.height))") }
        parts.append(ByteCountFormatter.string(fromByteCount: Int64(loaded.data.count), countStyle: .file))
        return parts.joined(separator: " · ")
    }

    static func age(of date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "\(seconds) s ago" }
        if seconds < 3600 { return "\(seconds / 60) min ago" }
        return date.formatted(date: .omitted, time: .shortened)
    }

    private func refresh() async {
        guard let host = model.session, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let received = try await host.pluginImage(sessionID: sessionID, view: view)
            guard !Task.isCancelled else { return }
            let data = received.data
            let decoded = await Task.detached(priority: .userInitiated) { () -> (UIImage, CGSize?)? in
                guard let image = ImageDecoding.image(from: data) else { return nil }
                return (image, ImageDecoding.pixelSize(of: data))
            }.value
            guard let decoded else {
                error = "The Mac sent an image this device can’t show (\(received.contentType))."
                return
            }
            loaded = Loaded(image: decoded.0, data: data, contentType: received.contentType, pixelSize: decoded.1, fetchedAt: Date())
            error = nil
        } catch {
            guard !Task.isCancelled else { return }
            self.error = (error as? RemoteClientError)?.userMessage ?? error.localizedDescription
        }
    }

    private static func autoRefreshKey(_ view: PluginViewSummary) -> String {
        "chauffeur.plugin.autoRefresh.\(view.id)"
    }
}
