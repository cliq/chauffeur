import Foundation

/// Google's Antigravity CLI (`agy`, the Gemini CLI successor), not the
/// Antigravity desktop app or the IDE's `agy` editor launcher.
public struct AntigravityProvider: AgentProvider {
    public init() {}
    public var kind: CLIKind { .antigravity }
    public var displayName: String { "Antigravity" }
    public var installURL: URL { URL(string: "https://antigravity.google/docs/getting-started?tab=cli")! }
    public var badgeColorName: String { "indigo" }
    public var defaultExecutable: String { "agy" }
    public var coordinationLimitation: String? { "Approval prompts and Esc interruptions are not reported; status updates at the next hook" }
    /// `--version` is a bare semver; the IDE launcher prints its version, commit and architecture.
    public func identifies(version: String) -> Bool {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 3 && Int(parts[0]).map { $0 >= 1 } == true && Int(parts[1]) != nil && Int(parts[2]) != nil
    }
    /// The help (on stderr) is Go's flag usage; the IDE launcher's starts `Usage: antigravity`.
    public func identifies(version: String, help: String) -> Bool {
        identifies(version: version) && help.contains("Usage of agy:") && help.contains("--prompt-interactive") && help.contains("--conversation")
    }
    /// The CLI keeps its settings in `~/.gemini/antigravity-cli` and plugins in
    /// `~/.gemini/config`, with no variable to select another profile.
    public var defaultHomeFolder: String { ".gemini/antigravity-cli" }
    /// Not read by the CLI. Only the default folder is supported, so no launch exports it.
    public var configurationEnvironmentKey: String { "CHAUFFEUR_ANTIGRAVITY_HOME" }
    public func environment(configurationDirectory: String) -> [String: String] { [:] }
    public var supportsConfigurationFolders: Bool { false }
    public var skillDiscovery: SkillDiscovery { .configurationDirectory }

    /// `--settings` carries Chauffeur's per-launch permission and trust layer.
    public var managedOptions: Set<String> {
        ["-c", "--continue", "--conversation", "-p", "--print", "--prompt", "-i", "--prompt-interactive", "--settings",
         "--output-format", "--input-format", "--json-schema", "--print-timeout", "--remote-agent", "--remote-control",
         "--project", "--new-project", "--disable-slash-commands"]
    }
    public var managedShortPrefixes: [String] { ["-c", "-p", "-i"] }
    public var valueOptions: Set<String> { ["--model", "--effort", "--mode", "--agent", "--log-file"] }
    public var flagOptions: Set<String> { ["--dangerously-skip-permissions", "--sandbox"] }

    public var modelSuggestions: [String] { [] }
    public var probesModels: Bool { true }
    public var reasoningSuggestions: [String] { ["low", "medium", "high", "xhigh", "max"] }
    public func recognize(_ argument: String, field: LaunchOptionField) -> LaunchOptionMatch {
        guard field != .autoApprove else { return .none }
        let option = field == .model ? "--model" : "--effort"
        if argument == option { return .separate }
        if argument.hasPrefix(option + "=") { return .inline(String(argument.dropFirst(option.count + 1))) }
        return .none
    }
    public func canonical(_ field: LaunchOptionField, value: String) -> [String] {
        field == .autoApprove ? [] : [field == .model ? "--model" : "--effort", value]
    }
    public var autoApprove: AutoApprovePolicy {
        AutoApprovePolicy(flag: "--dangerously-skip-permissions", caption: "Approves every tool call without prompting",
                          replacedFlags: ["--dangerously-skip-permissions"], replacedValueOptions: ["--mode"])
    }

    public func composerReadiness(activeLine: String) -> ComposerReadiness { .unrecognized }
    /// The prompt is a `>` line between two full-width rules, with a footer below.
    /// The empty composer looks the same while busy, except that the footer reads
    /// `esc to cancel` instead of `? for shortcuts`. Its mode hint (`Auto mode: …
    /// (shift+tab to cycle)`) is a placeholder: the cursor stays at its start.
    public func composerReadiness(screen: ComposerScreen) -> ComposerReadiness {
        let lines = screen.lines, y = screen.cursorY
        func isRule(_ index: Int) -> Bool {
            guard lines.indices.contains(index) else { return false }
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            return line.count >= 10 && line.allSatisfy { $0 == "─" }
        }
        guard lines.indices.contains(y), lines[y].hasPrefix(">"), isRule(y - 1), isRule(y + 1), lines.indices.contains(y + 2) else { return .unrecognized }
        let text = lines[y].dropFirst().trimmingCharacters(in: .whitespaces)
        let placeholder = text.hasSuffix("(shift+tab to cycle)") && screen.cursorX == 2
        guard text.isEmpty || placeholder else { return .inputPending }
        guard screen.cursorX == 2, lines[y + 2].trimmingCharacters(in: .whitespaces).hasPrefix("? for shortcuts") else { return .unrecognized }
        return .ready
    }

    /// The conversation starts with its first message, so Chauffeur cannot name it in advance.
    public var preassignsConversationID: Bool { false }
    /// `SessionStart` carries no source: it fires on the first message of each new
    /// conversation (launch, `/clear`, `/new`) and not on `--conversation` resume.
    public var identityChangingSources: Set<String> { [] }
    public func adoptsConversation(hookEvent: String?, source: String?) -> Bool { hookEvent == "SessionStart" }
    public var wakeStrategy: CoordinatorWakeStrategy { .typedPrompt }
    /// Plugin tools appear as `mcp_<plugin>_<server>_<tool>`, e.g. `mcp_chauffeur_chauffeur_inbox`.
    public var prefixesMCPToolsWithServer: Bool { true }
}
