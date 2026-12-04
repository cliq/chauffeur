import Foundation
import Testing
import ChauffeurCore
import ChauffeurRemoteProtocol
@testable import ChauffeurRuntimeKit

struct PluginCatalogTests {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-catalog-\(UUID())").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: PluginCatalog.folder(root: root), withIntermediateDirectories: true)
        return root
    }

    private func write(_ json: String, _ name: String, root: URL) throws {
        try Data(json.utf8).write(to: PluginCatalog.folder(root: root).appendingPathComponent(name))
    }

    @Test func loadsValidFilesAndReportsTheRest() throws {
        let root = try makeRoot(); defer { try? FileManager.default.removeItem(at: root) }
        try write(#"{"id":"ps5","title":"PS5","views":[{"id":"screen","title":"Screen","kind":"image","url":"http://127.0.0.1:8090/snapshot.jpg","refreshSeconds":0}]}"#, "ps5.json", root: root)
        try write("not json", "broken.json", root: root)
        try write(#"{"id":"ftp","title":"FTP","views":[{"id":"v","title":"V","kind":"image","url":"ftp://host/x"}]}"#, "ftp.json", root: root)
        try write(#"{"id":"ps5","title":"Again","views":[{"id":"v","title":"V","kind":"image","url":"http://x/"}]}"#, "zz-duplicate.json", root: root)
        try write(#"{"id":"twice","title":"T","views":[{"id":"v","title":"A","kind":"image","url":"http://x/"},{"id":"v","title":"B","kind":"image","url":"http://x/"}]}"#, "twice.json", root: root)
        try write("{}", "notes.txt", root: root)

        let (plugins, failures) = PluginCatalog.load(root: root)
        #expect(plugins.map(\.id) == ["ps5"])
        #expect(Set(failures.compactMap(\.path).map { URL(fileURLWithPath: $0).lastPathComponent }) == ["broken.json", "ftp.json", "zz-duplicate.json", "twice.json"])
        // A zero interval becomes one second rather than a busy loop on the phone.
        let views = PluginCatalog.summaries(plugins, folderPath: nil, workingDirectory: "/anywhere")
        #expect(views == [PluginViewSummary(pluginID: "ps5", viewID: "screen", pluginTitle: "PS5", title: "Screen", kind: "image", refreshSeconds: 1)])
    }

    @Test func aMissingFolderMeansNoPlugins() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("plugin-catalog-missing-\(UUID())")
        let loaded = PluginCatalog.load(root: root)
        #expect(loaded.plugins.isEmpty && loaded.failures.isEmpty)
    }

    @Test func matchesSessionsByRepositoryOrWorkingDirectory() throws {
        let root = try makeRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let repo = root.appendingPathComponent("repo"), other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let plugin = PluginDefinition(id: "p", title: "P", repositories: [repo.path], views: [.init(id: "v", title: "V", kind: "image", url: "http://x/")])

        // A worktree elsewhere still belongs to the repository's folder.
        #expect(PluginCatalog.matches(plugin, folderPath: repo.path, workingDirectory: "/elsewhere/worktree"))
        #expect(PluginCatalog.matches(plugin, folderPath: nil, workingDirectory: repo.appendingPathComponent("sub").path))
        #expect(!PluginCatalog.matches(plugin, folderPath: other.path, workingDirectory: other.path))
        // A sibling whose name starts the same is not inside the repository.
        #expect(!PluginCatalog.matches(plugin, folderPath: nil, workingDirectory: repo.path + "-copy"))
        var everywhere = plugin; everywhere.repositories = nil
        #expect(PluginCatalog.matches(everywhere, folderPath: other.path, workingDirectory: other.path))
    }
}

struct PhoneHTTPToolTests {
    private let sessionID = UUID()

    @Test func buildsTheRequestFromToolArguments() throws {
        let request = try PhoneHTTPTool.request(arguments: .object([
            "url": .string(" http://192.168.1.1/api "), "method": .string("post"), "headers": .array([.string("X-Key: a:b"), .string("Accept:json")]),
            "body": .string("ping"), "timeoutSeconds": .number(20), "allowInsecureTLS": .bool(true)
        ]), sessionID: sessionID, sessionTitle: "Agent")
        #expect(request.url == "http://192.168.1.1/api" && request.method == "POST" && request.sessionID == sessionID && request.sessionTitle == "Agent")
        #expect(request.headers == [HTTPHeaderField(name: "X-Key", value: "a:b"), HTTPHeaderField(name: "Accept", value: "json")])
        #expect(request.body == Data("ping".utf8) && request.timeoutSeconds == 20 && request.allowInsecureTLS)

        let defaults = try PhoneHTTPTool.request(arguments: .object(["url": .string("https://router.local/"), "bodyBase64": .string("AAEC")]), sessionID: sessionID, sessionTitle: nil)
        #expect(defaults.method == "GET" && defaults.timeoutSeconds == DeviceHTTPRequest.defaultTimeoutSeconds && !defaults.allowInsecureTLS)
        #expect(defaults.body == Data([0, 1, 2]))
    }

    @Test(arguments: [
        ["url": JSONValue.string("ftp://host/file")],
        ["url": .string("/relative")],
        ["url": .string("http://host/"), "method": .string("GE T")],
        ["url": .string("http://host/"), "headers": .array([.string("no colon")])],
        ["url": .string("http://host/"), "headers": .array([.string("Bad Name: x")])],
        ["url": .string("http://host/"), "body": .string("a"), "bodyBase64": .string("YQ==")],
        ["url": .string("http://host/"), "bodyBase64": .string("%%%")]
    ])
    func refusesInvalidArguments(arguments: [String: JSONValue]) {
        #expect(throws: ChauffeurError.self) { _ = try PhoneHTTPTool.request(arguments: .object(arguments), sessionID: sessionID, sessionTitle: nil) }
    }

    @Test func returnsShortTextInlineAndSavesTheRest() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("phone-http-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let json = DeviceHTTPResponse(status: 200, url: "http://10.0.0.1/", headers: [HTTPHeaderField(name: "content-type", value: "application/json")], body: Data(#"{"ok":true}"#.utf8))
        let inline = try PhoneHTTPTool.result(json, requestID: UUID(), maxBytes: 100, folder: folder)
        #expect(inline["status"] == .number(200) && inline["body"] == .string(#"{"ok":true}"#) && inline["bodyPath"] == .null)
        #expect(inline["contentType"] == .string("application/json") && inline["headers"] == .array([.string("content-type: application/json")]))

        let tooLong = try PhoneHTTPTool.result(json, requestID: UUID(), maxBytes: 4, folder: folder)
        let textPath = try #require(tooLong["bodyPath"].string)
        let savedText = try Data(contentsOf: URL(fileURLWithPath: textPath))
        #expect(tooLong["body"] == .null && textPath.hasSuffix(".json") && savedText == json.body)

        let png = DeviceHTTPResponse(status: 200, url: "http://10.0.0.1/a.png", headers: [HTTPHeaderField(name: "Content-Type", value: "image/png")], body: Data([0x89, 0x50]), truncated: true)
        let binary = try PhoneHTTPTool.result(png, requestID: UUID(), maxBytes: 100, folder: folder)
        let binaryPath = try #require(binary["bodyPath"].string)
        #expect(binary["truncated"] == .bool(true) && binary["byteCount"] == .number(2))
        let savedBinary = try Data(contentsOf: URL(fileURLWithPath: binaryPath))
        #expect(savedBinary == png.body)
        let attributes = try FileManager.default.attributesOfItem(atPath: binaryPath)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }
}
