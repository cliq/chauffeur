import Foundation
import Testing
@testable import ChauffeurCore
@testable import ChauffeurRuntimeKit

struct AntigravityIntegrationTests {
    static let conversation = "72b6e802-c16f-4d88-961f-a842d628a294"

    struct Fixture {
        let root: URL
        var home: String { root.appendingPathComponent("home").path }
        var plugin: URL { root.appendingPathComponent("home/.gemini/config/plugins/chauffeur") }
        var integration: URL { root.appendingPathComponent("integration") }
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("integration"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("home/.gemini/antigravity-cli"), withIntermediateDirectories: true)
        }
        func session(configuration: String? = nil, task: String? = nil, arguments: [String] = []) -> Session {
            let team = PresetSet(name: "Personal")
            var preset = AgentPreset(setID: team.id, name: "Antigravity", kind: .antigravity, executable: "agy", configurationDirectory: configuration ?? home + "/.gemini/antigravity-cli")
            preset.arguments = arguments
            let launch = LaunchSnapshot(preset: preset, set: team, executablePath: "/bin/agy", executableVersion: "1.5.15", workingDirectory: "/tmp/checkout", additionalPaths: ["/tmp/extra"])
            var session = Session(projectID: UUID(), groupID: UUID(), title: "Antigravity", launch: launch, folderID: UUID())
            session.initialTask = task
            return session
        }
        func launch(_ session: Session, coordination: Bool = true, resume: Bool = false, arguments: [String] = []) throws -> ProviderLaunch {
            try AntigravityIntegration().launch(LaunchContext(session: session, userArguments: arguments, endpoint: "http://127.0.0.1:1234/mcp", ctlPath: "/tmp/chauffeurctl", integrationDirectory: integration,
                                                              coordination: coordination, resume: resume, preparation: LaunchPreparation()), home: home)
        }
    }

    @Test func launchesInteractivelyWithTheTaskAndResumesByConversation() throws {
        let fixture = try Fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        var session = fixture.session(task: "-x starts with a dash")
        let settings = fixture.integration.appendingPathComponent("settings.json").path
        let fresh = try fixture.launch(session)
        #expect(fresh.arguments == ["--add-dir", "/tmp/extra", "--settings", settings, "--prompt-interactive=-x starts with a dash"])
        #expect(fresh.environment == ["CHAUFFEUR_ANTIGRAVITY_ENDPOINT": "http://127.0.0.1:1234/mcp"])
        session.nativeConversationID = Self.conversation.uppercased()
        let resumed = try fixture.launch(session, resume: true)
        #expect(resumed.arguments == ["--add-dir", "/tmp/extra", "--settings", settings, "--conversation=\(Self.conversation)"])
        let basic = try fixture.launch(fixture.session(task: "task"), coordination: false)
        #expect(basic.arguments == ["--add-dir", "/tmp/extra", "--prompt-interactive=task"])
        #expect(basic.environment.isEmpty)
    }

    @Test func settingsAllowChauffeurToolsAndTrustWorkerCheckouts() throws {
        let fixture = try Fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try fixture.launch(fixture.session(), arguments: ["--dangerously-skip-permissions"])
        let settings = try JSONCoding.decode(JSONValue.self, from: Data(contentsOf: fixture.integration.appendingPathComponent("settings.json")))
        #expect(settings["permissions"]["allow"] == .array([.string("mcp(chauffeur_chauffeur/*)")]))
        #expect(settings["trustedWorkspaces"] == .array([.string("/tmp/checkout")]))
        // A user-driven session answers workspace trust itself.
        #expect(AntigravityIntegration.launchSettings(coordination: true, autoApprove: false, workingDirectory: "/tmp/checkout").flatMap { try? JSONCoding.decode(JSONValue.self, from: $0) }?["trustedWorkspaces"] == .null)
        #expect(AntigravityIntegration.launchSettings(coordination: false, autoApprove: false, workingDirectory: "/tmp/checkout") == nil)
    }

    @Test func onlyTheDefaultProfileIsSupported() throws {
        let fixture = try Fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        #expect(throws: ChauffeurError.self) { try fixture.launch(fixture.session(configuration: fixture.root.path)) }
    }

    @Test func sharedPluginHoldsNoSessionSecretsAndPreservesOtherPlugins() throws {
        let fixture = try Fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = fixture.session()
        _ = try fixture.launch(session)
        let files = try FileManager.default.contentsOfDirectory(atPath: fixture.plugin.path).sorted()
        #expect(files == ["hooks.json", "mcp_config.json", "plugin.json"])
        for file in files {
            let text = try String(contentsOf: fixture.plugin.appendingPathComponent(file), encoding: .utf8)
            #expect(!text.contains(session.id.uuidString) && !text.contains("http://127.0.0.1"))
        }
        let mcp = try JSONCoding.decode(JSONValue.self, from: Data(contentsOf: fixture.plugin.appendingPathComponent("mcp_config.json")))["mcpServers"]["chauffeur"]
        #expect(mcp["args"] == .array([.string("-c"), .string(#"exec "${CHAUFFEUR_CTL:-/tmp/chauffeurctl}" antigravity-mcp"#)]))
        #expect(mcp["timeoutSeconds"].int == 360)
        #expect(mcp["tools"]["inbox"]["eager"].bool == true)
        #expect(mcp["tools"]["chauffeur_inbox"] == .null)
        let hooks = try JSONCoding.decode(JSONValue.self, from: Data(contentsOf: fixture.plugin.appendingPathComponent("hooks.json")))["chauffeur"]
        guard case .object(let events) = hooks else { Issue.record("hooks.json has no chauffeur group"); return }
        #expect(Set(events.keys) == ["SessionStart", "PreInvocation", "PostToolUse", "Stop"])

        // Another plugin named chauffeur, or a disabled one, is left alone.
        try Data(#"{"name":"chauffeur","description":"Someone else's"}"#.utf8).write(to: fixture.plugin.appendingPathComponent("plugin.json"))
        #expect(throws: ChauffeurError.self) { try fixture.launch(session) }
        try Data(#"{"name":"chauffeur","description":"Chauffeur session coordination.","disabled":true}"#.utf8).write(to: fixture.plugin.appendingPathComponent("plugin.json"))
        #expect(throws: ChauffeurError.self) { try fixture.launch(session) }
        _ = try fixture.launch(session, coordination: false)
        // `agy plugin disable chauffeur` records the choice beside the plugins folder.
        try FileManager.default.removeItem(at: fixture.plugin)
        try Data(#"{"plugins":{"chauffeur":{"enabled":false}}}"#.utf8).write(to: fixture.plugin.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("config.json"))
        #expect(throws: ChauffeurError.self) { try fixture.launch(session) }
        #expect(!FileManager.default.fileExists(atPath: fixture.plugin.path))
    }

    @Test func pluginHooksAreInertOutsideCoordinatedLaunches() async throws {
        let files = try AntigravityIntegration.pluginFiles(ctlPath: "/tmp/chauffeurctl")
        let hooks = try JSONCoding.decode(JSONValue.self, from: try #require(files["hooks.json"]))["chauffeur"]
        let commands: [(String, String)] = [
            ("SessionStart", try #require(hooks["SessionStart"].array.first?["command"].string)),
            ("PreInvocation", try #require(hooks["PreInvocation"].array.first?["command"].string)),
            ("PostToolUse", try #require(hooks["PostToolUse"].array.first?["hooks"].array.first?["command"].string)),
            ("Stop", try #require(hooks["Stop"].array.first?["command"].string))
        ]
        for (_, command) in commands {
            let ordinary = try await ProcessRunner.run("/bin/sh", ["-c", command], environment: ["CHAUFFEUR_CTL": "/bin/echo", "PATH": "/usr/bin:/bin"])
            #expect(ordinary.output.trimmingCharacters(in: .whitespacesAndNewlines) == "{}")
        }
        let coordinated = ["CHAUFFEUR_ANTIGRAVITY_TOKEN": "fixture", "CHAUFFEUR_CTL": "/bin/echo", "PATH": "/usr/bin:/bin"]
        let stop = try await ProcessRunner.run("/bin/sh", ["-c", commands[3].1], environment: coordinated)
        #expect(stop.output.trimmingCharacters(in: .whitespacesAndNewlines) == "inbox-hook --provider antigravity --report-stop")
        // Status-only hooks print their own `{}`, never the helper's output.
        let tool = try await ProcessRunner.run("/bin/sh", ["-c", commands[2].1], environment: coordinated)
        #expect(tool.output.trimmingCharacters(in: .whitespacesAndNewlines) == "{}")
    }

    @Test func parsesModelListAndSignInStatus() {
        let listing = "Fetching available models...\ngemini-3.8-flash-high\tGemini 3.8 Flash (High)\nclaude-opus-4-6-thinking\tClaude Opus 4.6 (Thinking)\n"
        #expect(AntigravityIntegration.parseModels(listing) == ["gemini-3.8-flash-high", "claude-opus-4-6-thinking"])
        #expect(AntigravityAuthentication.status(output: listing, exitStatus: 0).phase == .connected)
        #expect(AntigravityAuthentication.status(output: "Fetching available models...\nError: Please sign in to view available models. Launch the CLI without arguments to sign in.", exitStatus: 1).phase == .signInRequired)
        #expect(AntigravityAuthentication.status(output: "unexpected", exitStatus: 0).phase == .unableToVerify)
    }
}
