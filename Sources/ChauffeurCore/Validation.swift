import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct ChauffeurError: Error, Codable, Equatable, Sendable, LocalizedError {
    public var code: String
    public var message: String
    public var path: String?
    public init(_ code: String, _ message: String, path: String? = nil) { self.code = code; self.message = message; self.path = path }
    public var errorDescription: String? { path.map { "\(message) (\($0))" } ?? message }
}

public enum Validation {
    public static func require(_ condition: Bool, _ message: String) throws { if !condition { throw ChauffeurError("invalid", message) } }
    public static func name(_ value: String) throws {
        try require(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.count <= 240 && !value.contains("\0"), "Name must contain 1–240 characters")
    }
    public static func absolutePath(_ value: String) throws { try require(value.hasPrefix("/") && !value.contains("\0"), "Path must be absolute") }
    public static func unique<T: Hashable>(_ values: [T], field: String) throws { try require(Set(values).count == values.count, "Duplicate \(field)") }
}

public enum Paths {
    public static var applicationSupport: URL {
        AppBuild.current.applicationSupport
    }
    public static var worktreeRoot: URL { AppBuild.current.worktreeRoot }
    public static func canonical(_ path: String) -> String {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
        if let resolved = realpath(url.path, nil) { defer { free(resolved) }; return String(cString: resolved) }
        if url.path == "/" { return "/" }
        // realpath also normalizes macOS /var -> /private/var aliases, unlike
        // Foundation's resolver. Preserve that identity for missing leaf paths.
        return URL(fileURLWithPath: canonical(url.deletingLastPathComponent().path)).appendingPathComponent(url.lastPathComponent).path
    }
    /// Whether a directory is confirmed gone: nothing is at the path, or something other than a
    /// directory is. A path that can't be checked, for example without permission, isn't missing.
    public static func directoryIsMissing(_ path: String) -> Bool {
        var info = stat()
        if stat(path, &info) == 0 { return (info.st_mode & S_IFMT) != S_IFDIR }
        return errno == ENOENT || errno == ENOTDIR
    }
    public static func directory(_ path: String) throws -> String {
        try Validation.absolutePath(path)
        let resolved = canonical(path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ChauffeurError("missing_directory", "Directory is missing. Relink it before launching", path: path)
        }
        guard FileManager.default.isReadableFile(atPath: resolved), FileManager.default.isExecutableFile(atPath: resolved) else {
            throw ChauffeurError("inaccessible_directory", "Directory is not readable/searchable", path: path)
        }
        return resolved
    }
    public static func executable(_ value: String, environment: [String: String]) throws -> String {
        let candidates = value.contains("/") ? [value] : (environment["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin").split(separator: ":").map { "\($0)/\(value)" }
        if let candidate = candidates.map(canonical).first(where: { FileManager.default.isExecutableFile(atPath: $0) && (try? URL(fileURLWithPath: $0).resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }) {
            return candidate
        }
        throw ChauffeurError("missing_executable", "Executable was not found or is not executable. Select its full path", path: value)
    }
    public static func slug(_ name: String) -> String {
        let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        let parts = folded.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        return String((parts.isEmpty ? "untitled" : parts.joined(separator: "-")).prefix(64))
    }
}

public enum LaunchPolicy {
    // Start with the login environment, never an environment inherited from a
    // parent agent. Strip provider routing/auth and nested CLI session identity.
    public static let deniedPrefixes = ["CODEX_", "CLAUDE_", "CLAUDECODE", "OPENCODE_", "KIMI_", "ANTIGRAVITY_", "PI_", "OPENAI_", "ANTHROPIC_", "AZURE_OPENAI_", "CHAUFFEUR_", "AWS_", "GOOGLE_", "VERTEX_", "BEDROCK_"]
    public static let deniedNames: Set<String> = ["TMUX", "TMUX_PANE", "OPENCODE", "GOOGLE_APPLICATION_CREDENTIALS", "CLOUD_ML_REGION", "BASH_ENV", "ENV", "ZDOTDIR", "NODE_OPTIONS", "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH", "MAIN_REPO", "WORKTREE"]
    /// Removes inherited provider credentials, alternate profile selectors and
    /// nested Chauffeur/session state. Callers add only the explicit profile
    /// selector and grants appropriate to the process they are launching.
    public static func sanitizedEnvironment(base: [String: String]) -> [String: String] {
        base.filter { key, _ in
            !deniedNames.contains(key) && !deniedPrefixes.contains(where: key.hasPrefix)
        }
    }
    /// A launch's configuration directory. It must exist unless the launch uses the provider's default, which the CLI
    /// creates on its first run: a team without a directory (`allowMissing`), or one the provider doesn't export at all
    /// (OpenCode's `~/.config/opencode`), as for a freshly installed CLI launched from the seeded preset.
    public static func configurationDirectory(_ path: String, kind: CLIKind, allowMissing: Bool = false) throws -> String {
        allowMissing || !configurationMustExist(path, kind: kind) ? Paths.canonical(path) : try Paths.directory(path)
    }
    static func configurationMustExist(_ path: String, kind: CLIKind) -> Bool {
        kind.provider?.environment(configurationDirectory: Paths.canonical(path)).isEmpty != true
    }

    public static func environment(base: [String: String], preset: AgentPreset, projectID: UUID, sessionID: UUID, token: String, configurationEnvironment: [String: String]? = nil, allowMissingConfiguration: Bool = false) throws -> [String: String] {
        let directory = try configurationDirectory(preset.configurationDirectory, kind: preset.kind, allowMissing: allowMissingConfiguration)
        var result = sanitizedEnvironment(base: base)
        if let configurationEnvironment {
            let selectors = Set(AgentProviders.all.map(\.configurationEnvironmentKey))
            for (key, value) in configurationEnvironment where selectors.contains(key) { result[key] = value }
        }
        // The resolved agent directory takes precedence over the team defaults.
        // Remove the selector first: some providers express their default as no variable.
        if let provider = preset.kind.provider {
            result.removeValue(forKey: provider.configurationEnvironmentKey)
            result.merge(provider.environment(configurationDirectory: directory)) { _, profile in profile }
        }
        result["CHAUFFEUR_SESSION_ID"] = sessionID.uuidString
        // A deep link other tools can open to reveal this terminal: it launches
        // the app, opens the project window, selects the worktree and focuses
        // the session. The scheme differs per build, so the full URL is exported.
        result["CHAUFFEUR_SESSION_URL"] = SessionRoute(projectID: projectID, sessionID: sessionID).url.absoluteString
        // A shell has no MCP integration, so it never receives a grant token.
        if preset.kind.isAgent { result["CHAUFFEUR_SESSION_TOKEN"] = token }
        result["TERM"] = "xterm-256color"
        result["COLORTERM"] = "truecolor"
        return result
    }

    public static func validateAdditionalDirectories(_ paths: [String], preset: AgentPreset) throws {
        guard !paths.isEmpty else { return }
        try preset.kind.provider?.validateAdditionalDirectories(arguments: preset.arguments)
    }

    /// Options no provider may receive from a preset: Chauffeur sets them per launch.
    public static let commonManagedOptions: Set<String> = ["--", "--add-dir", "--worktree", "--resume", "--continue", "--session-id", "--fork-session", "--remote", "--remote-auth-token-env", "--cloud", "--teleport"]

    public static func validateArguments(_ arguments: [String], kind: CLIKind) throws {
        guard let provider = kind.provider else {
            for argument in arguments { try Validation.require(!argument.contains("\0") && !argument.contains("\n"), "Arguments cannot contain NUL or newlines") }
            return
        }
        let blocked = commonManagedOptions.union(provider.managedOptions)
        for (validationIndex, argument) in arguments.enumerated() {
            try Validation.require(!argument.contains("\0") && !argument.contains("\n"), "Arguments cannot contain NUL or newlines")
            let key = String(argument.split(separator: "=", maxSplits: 1).first ?? "")
            let shortConflict = provider.managedShortPrefixes.contains { key.hasPrefix($0) && key != $0 }
            let value = argument.firstIndex(of: "=").map { String(argument[argument.index(after: $0)...]) } ?? arguments.dropFirst(validationIndex + 1).first
            guard !blocked.contains(key) || provider.permitsManaged(key, value: value), !shortConflict else {
                throw ChauffeurError("managed_argument", "\(key) conflicts with Chauffeur-managed launch fields")
            }
        }
        // A conservative option/value grammar rejects CLI subcommands and task
        // positionals while preserving explicit native model/permission options.
        let takesValue = provider.valueOptions, flags = provider.flagOptions
        var index = 0
        while index < arguments.count {
            try Validation.require(!arguments[index].hasPrefix("—") && !arguments[index].hasPrefix("–"), "Replace the typographic dash at the start of an option with two hyphens (--)")
            let parts = arguments[index].split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(parts[0])
            if takesValue.contains(key) {
                if kind == .pi { try Validation.require(parts.count == 1, "Pi options require a separate value") }
                if parts.count == 1 {
                    index += 1
                    try Validation.require(index < arguments.count && !arguments[index].hasPrefix("-"), "\(key) requires an explicit value")
                }
            } else {
                try Validation.require(flags.contains(key) && parts.count == 1, "Unsupported launch argument \(key). Use the dedicated launch fields or a supported native option")
            }
            index += 1
        }
    }
}
