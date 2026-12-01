import Foundation
import ChauffeurCore

public struct AntigravityIntegration: ProviderIntegration {
    public init() {}
    public var provider: any AgentProvider { AntigravityProvider() }

    /// The plugin's name and its MCP server's key. Antigravity namespaces plugin
    /// servers as `<plugin>_<server>` and names eager tools `mcp_<server>_<tool>`.
    static let pluginName = "chauffeur"
    static let mcpServerName = "\(pluginName)_chauffeur"

    /// `--help` goes to stderr.
    public func capabilities(executable: String, environment: [String: String], modelCache: URL?) async throws -> CLICapabilities {
        let probe = try await CLIAdapter.probeOutput(executable: executable, environment: environment)
        let help = probe.help + "\n" + probe.helpError
        let identified = provider.identifies(version: probe.version, help: help)
        if identified, let modelCache {
            // Suggestions only: listing never delays or fails the launch.
            Task.detached { await Self.refreshModels(executable: executable, environment: environment, cache: modelCache) }
        }
        return CLICapabilities(version: String(probe.version.prefix(200)), coordination: identified, statusSignals: identified,
                               additionalDirectories: identified && help.contains("--add-dir"), resume: identified && help.contains("--conversation"),
                               delegatedYOLO: identified && help.contains(provider.autoApprove.flag), limitation: identified ? provider.coordinationLimitation : CLIAdapter.unidentifiedLimitation)
    }

    /// `agy models` needs a signed-in account and lists models without running one.
    static func refreshModels(executable: String, environment: [String: String], cache: URL) async {
        guard let listed = try? await ProcessRunner.run(executable, ["models"], environment: environment, timeout: 30, outputLimit: 256 * 1024), listed.status == 0 else { return }
        let models = parseModels(listed.output)
        guard !models.isEmpty else { return }
        try? ModelSuggestionCache.store(models, kind: .antigravity, executable: executable, configurationDirectory: "", at: cache)
    }

    /// One `<id>\t<label>` per model, after a `Fetching available models...` line.
    static func parseModels(_ output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let columns = line.split(separator: "\t", maxSplits: 1)
            guard columns.count == 2, let id = columns.first.map(String.init), !id.isEmpty,
                  id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-._".contains($0)) }) else { return nil }
            return id
        }
    }

    public func launch(_ context: LaunchContext) throws -> ProviderLaunch {
        try launch(context, home: FileManager.default.homeDirectoryForCurrentUser.path)
    }

    func launch(_ context: LaunchContext, home: String) throws -> ProviderLaunch {
        let session = context.session
        guard Paths.canonical(session.launch.configurationPath) == Paths.canonical(provider.defaultConfigurationDirectory(home: home)) else {
            throw ChauffeurError("unsupported_configuration", "Antigravity CLI has a single profile in ~/.gemini/antigravity-cli. Select its default folder for this team")
        }
        var arguments = context.userArguments
        for path in session.launch.additionalPaths { arguments += ["--add-dir", path] }
        if context.coordination {
            // Plugins live in `~/.gemini/config/plugins`, beside the CLI's own folder.
            let plugins = URL(fileURLWithPath: session.launch.configurationPath).deletingLastPathComponent().appendingPathComponent("config/plugins")
            try Self.installPlugin(root: plugins.appendingPathComponent(Self.pluginName), ctlPath: context.ctlPath)
        }
        if let settings = Self.launchSettings(coordination: context.coordination, autoApprove: arguments.contains(provider.autoApprove.flag), workingDirectory: session.launch.workingDirectory) {
            let url = context.integrationDirectory.appendingPathComponent("settings.json")
            try settings.write(to: url, options: .atomic)
            arguments += ["--settings", url.path]
        }
        if context.resume { arguments.append("--conversation=" + (try context.resumeID(provider)).lowercased()) }
        // An attached value keeps a task that starts with a dash from reading as an option.
        else if let task = session.initialTask, !task.isEmpty { arguments.append("--prompt-interactive=" + task) }
        // The runtime supplies the session token after resolving the coordinated launch.
        return ProviderLaunch(arguments: arguments, environment: context.coordination ? ["CHAUFFEUR_ANTIGRAVITY_ENDPOINT": context.endpoint] : [:])
    }

    /// This launch's `--settings` layer, never saved by the CLI: Chauffeur's tools run
    /// without a prompt, and an auto-approved session (a delegated worker) also trusts
    /// its checkout, since `--dangerously-skip-permissions` still asks about workspace trust.
    static func launchSettings(coordination: Bool, autoApprove: Bool, workingDirectory: String) -> Data? {
        var settings: [String: JSONValue] = [:]
        if coordination { settings["permissions"] = .object(["allow": .array([.string("mcp(\(mcpServerName)/*)")])]) }
        if autoApprove { settings["trustedWorkspaces"] = .array([.string(workingDirectory)]) }
        guard !settings.isEmpty else { return nil }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try? encoder.encode(JSONValue.object(settings))
    }

    /// The CLI has no per-launch hook or MCP options, so a shared plugin carries them.
    /// Its commands hold only the helper path and environment references, never a
    /// session ID or token: outside a coordinated launch every hook prints `{}` and
    /// the MCP helper lists no tools.
    static func pluginFiles(ctlPath: String) throws -> [String: Data] {
        let coordinated = "[ -n \"${CHAUFFEUR_ANTIGRAVITY_TOKEN:-}\" ] && [ -n \"${CHAUFFEUR_CTL:-}\" ]"
        func status(_ event: String) -> JSONValue {
            .object(["type": .string("command"), "timeout": .number(5),
                     "command": .string("if \(coordinated); then \"${CHAUFFEUR_CTL}\" event \(event) >/dev/null 2>&1; fi; echo '{}'")])
        }
        func inbox(_ flag: String) -> JSONValue {
            .object(["type": .string("command"), "timeout": .number(5),
                     "command": .string("if \(coordinated); then exec \"${CHAUFFEUR_CTL}\" inbox-hook --provider antigravity \(flag); else echo '{}'; fi")])
        }
        let hooks: JSONValue = .object([pluginName: .object([
            "SessionStart": .array([status("session-start")]),
            "PreInvocation": .array([inbox("--report-running")]),
            "PostToolUse": .array([.object(["matcher": .string(""), "hooks": .array([status("running")])])]),
            "Stop": .array([inbox("--report-stop")])
        ])])
        // A launch runs its own runtime's helper; elsewhere the last installer's.
        let bridge = "exec \"${CHAUFFEUR_CTL:-\(ctlPath.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "$", with: "\\$").replacingOccurrences(of: "`", with: "\\`"))}\" antigravity-mcp"
        // Eager tools are offered by name; lazy ones need a lookup step first.
        let eager = MCPTools.definitions.compactMap { MCPTools.withoutPrefix($0)["name"].string }
        let mcp: JSONValue = .object(["mcpServers": .object(["chauffeur": .object([
            "command": .string("/bin/sh"), "args": .array([.string("-c"), .string(bridge)]),
            // Inbox waits last up to 300 s; the default tool timeout is 180 s.
            "timeoutSeconds": .number(360),
            "tools": .object(Dictionary(uniqueKeysWithValues: eager.map { ($0, JSONValue.object(["eager": .bool(true)])) }))
        ])])])
        let manifest: JSONValue = .object(["name": .string(pluginName), "displayName": .string("Chauffeur"), "version": .string("1.0.0"),
                                           "description": .string("Chauffeur session coordination. Inactive outside Chauffeur sessions.")])
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return ["plugin.json": try encoder.encode(manifest), "hooks.json": try encoder.encode(hooks), "mcp_config.json": try encoder.encode(mcp)]
    }

    /// Writes changed files only. A folder with another plugin's manifest is preserved,
    /// and a plugin the user disabled (`agy plugin disable`, recorded in
    /// `~/.gemini/config/config.json`, or `disabled` in its manifest) stays disabled.
    static func installPlugin(root: URL, ctlPath: String) throws {
        let manager = FileManager.default
        let config = root.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("config.json")
        if let data = try? Data(contentsOf: config), (try? JSONCoding.decode(JSONValue.self, from: data))?["plugins"][pluginName]["enabled"].bool == false {
            throw ChauffeurError("antigravity_plugin", "The Chauffeur plugin is disabled in Antigravity. Enable it with `agy plugin enable \(pluginName)` before enabling coordination", path: root.path)
        }
        let manifestURL = root.appendingPathComponent("plugin.json")
        if let data = try? Data(contentsOf: manifestURL) {
            let existing = try? JSONCoding.decode(JSONValue.self, from: data)
            guard existing?["name"].string == pluginName, existing?["description"].string?.hasPrefix("Chauffeur session coordination") == true else {
                throw ChauffeurError("antigravity_plugin", "Another Antigravity plugin is installed as “\(pluginName)”; it was preserved. Remove it before enabling coordination", path: root.path)
            }
            if existing?["disabled"].bool == true {
                throw ChauffeurError("antigravity_plugin", "The Chauffeur plugin is disabled in Antigravity. Enable it with `agy plugin enable \(pluginName)` before enabling coordination", path: root.path)
            }
        }
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        for (name, data) in try pluginFiles(ctlPath: ctlPath) {
            let url = root.appendingPathComponent(name)
            if (try? Data(contentsOf: url)) != data { try data.write(to: url, options: .atomic) }
        }
    }
}
