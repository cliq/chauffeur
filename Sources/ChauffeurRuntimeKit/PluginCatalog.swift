import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import ChauffeurCore
import ChauffeurRemoteProtocol

/// A plugin file in `<data root>/plugins/`: views the phone can show for sessions in some repositories.
/// The user writes these files on the host; they are never read from a repository.
struct PluginDefinition: Decodable, Equatable {
    struct View: Decodable, Equatable {
        var id: String
        var title: String
        var kind: String
        var url: String
        var refreshSeconds: Int?
        /// Shown with fetch errors, such as how to start the service the URL points at.
        var hint: String?
    }

    var id: String
    var title: String
    /// Main checkouts whose sessions (worktrees included) see the plugin; `nil` means every session.
    var repositories: [String]?
    var views: [View]
}

/// Loads plugin files and fetches what their views point at. Files are read on every call, so an edit
/// applies without restarting the runtime.
enum PluginCatalog {
    static let fetchTimeout: TimeInterval = 5

    static func folder(root: URL) -> URL { root.appendingPathComponent("plugins", isDirectory: true) }

    /// Every valid plugin file, by file name. A file that does not parse or validate is skipped and
    /// reported, and never hides the others.
    static func load(root: URL) -> (plugins: [PluginDefinition], failures: [ChauffeurError]) {
        let folder = folder(root: root)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return ([], []) }
        var plugins: [PluginDefinition] = [], failures: [ChauffeurError] = [], seen = Set<String>()
        for name in names.sorted() where name.hasSuffix(".json") && !name.hasPrefix(".") {
            let url = folder.appendingPathComponent(name)
            do {
                let plugin = try validated(JSONDecoder().decode(PluginDefinition.self, from: Data(contentsOf: url)))
                guard seen.insert(plugin.id).inserted else {
                    throw ChauffeurError("plugin_invalid", "Another plugin file already uses the id \(plugin.id)")
                }
                plugins.append(plugin)
            } catch let error as ChauffeurError {
                failures.append(ChauffeurError(error.code, error.message, path: url.path))
            } catch {
                failures.append(ChauffeurError("plugin_invalid", "The plugin file could not be read: \(error.localizedDescription)", path: url.path))
            }
        }
        return (plugins, failures)
    }

    static func validated(_ plugin: PluginDefinition) throws -> PluginDefinition {
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw ChauffeurError("plugin_invalid", message) }
        }
        try require(!plugin.id.trimmingCharacters(in: .whitespaces).isEmpty, "A plugin needs an id")
        try require(!plugin.views.isEmpty, "Plugin \(plugin.id) has no views")
        var viewIDs = Set<String>()
        for view in plugin.views {
            try require(!view.id.trimmingCharacters(in: .whitespaces).isEmpty, "A view of plugin \(plugin.id) has no id")
            try require(viewIDs.insert(view.id).inserted, "Plugin \(plugin.id) has two views with the id \(view.id)")
            let scheme = URL(string: view.url)?.scheme?.lowercased()
            try require(scheme == "http" || scheme == "https", "View \(view.id) of plugin \(plugin.id) needs an http or https url")
        }
        return plugin
    }

    /// Whether a session in `folderPath` (its repository's main checkout) running in `workingDirectory`
    /// sees the plugin. Sessions in a repository's worktrees share its folder, so they match too.
    static func matches(_ plugin: PluginDefinition, folderPath: String?, workingDirectory: String) -> Bool {
        guard let repositories = plugin.repositories else { return true }
        let working = Paths.canonical(workingDirectory)
        return repositories.map(Paths.canonical).contains { repository in
            folderPath.map(Paths.canonical) == repository || working == repository || working.hasPrefix(repository.hasSuffix("/") ? repository : repository + "/")
        }
    }

    static func summaries(_ plugins: [PluginDefinition], folderPath: String?, workingDirectory: String) -> [PluginViewSummary] {
        plugins.filter { matches($0, folderPath: folderPath, workingDirectory: workingDirectory) }.flatMap { plugin in
            plugin.views.map {
                PluginViewSummary(pluginID: plugin.id, viewID: $0.id, pluginTitle: plugin.title, title: $0.title, kind: $0.kind,
                                  refreshSeconds: $0.refreshSeconds.map { max(1, $0) })
            }
        }
    }

    /// Fetches an image view's URL. Only images up to `PluginImage.maxBytes` are returned.
    static func fetchImage(_ view: PluginDefinition.View, pluginID: String) async throws -> PluginImage {
        guard let url = URL(string: view.url) else { throw ChauffeurError("plugin_invalid", "The view's url is not valid") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = fetchTimeout
        configuration.timeoutIntervalForResource = fetchTimeout
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        func failure(_ message: String) -> ChauffeurError {
            ChauffeurError("plugin_fetch_failed", [message, view.hint].compactMap { $0 }.joined(separator: " "))
        }
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(from: url) }
        catch { throw failure("Couldn't reach \(view.url): \(error.localizedDescription).") }
        let http = response as? HTTPURLResponse
        guard let status = http?.statusCode, (200..<300).contains(status) else {
            throw failure("\(view.url) answered with status \(http?.statusCode ?? 0).")
        }
        let contentType = (http?.value(forHTTPHeaderField: "Content-Type") ?? "").split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        guard contentType.hasPrefix("image/") else {
            throw failure("\(view.url) did not return an image (\(contentType.isEmpty ? "no content type" : contentType)).")
        }
        guard data.count <= PluginImage.maxBytes else {
            throw ChauffeurError("plugin_image_too_large", "The image from \(view.url) is larger than \(PluginImage.maxBytes / 1_048_576) MB.")
        }
        return PluginImage(pluginID: pluginID, viewID: view.id, contentType: contentType, fetchedAt: Date(), data: data)
    }
}
