import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
#if canImport(OSLog)
import OSLog
#endif
import ChauffeurCore
import ChauffeurRuntimeKit

@main struct ChauffeurRuntimeMain {
    static func main() async {
        var logs: RuntimeLogStore?
        let runtimeID = UUID()
        do {
            var args = Array(CommandLine.arguments.dropFirst())
            var root = Paths.applicationSupport
            var port: Int?
            while let option = args.first {
                args.removeFirst()
                switch option {
                case "--data-dir": guard !args.isEmpty else { throw ChauffeurError("usage", "--data-dir requires a path") }; root = URL(fileURLWithPath: args.removeFirst())
                case "--mcp-port": guard !args.isEmpty, let value = Int(args.removeFirst()), (0...65535).contains(value) else { throw ChauffeurError("usage", "--mcp-port requires 0–65535") }; port = value
                case "--help": print("ChauffeurRuntime [--data-dir PATH] [--mcp-port PORT]\nNormally started by Chauffeur's per-user LaunchAgent (systemd user unit on Linux)."); return
                default: throw ChauffeurError("usage", "Unknown runtime option")
                }
            }
            let executable = try Platform.currentExecutable()
            #if DEBUG && os(macOS)
            // A Debug app's LaunchAgent survives reboots, and launchd starts it at
            // login. Stay down unless the Debug app started this service in this
            // boot. The Debug plist does not restart a job that exits successfully.
            if getppid() == 1, executable.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "Contents",
               !DebugServiceBoot.startedThisBoot(dataRoot: root) {
                Logger(subsystem: "dev.chauffeur.runtime", category: "startup").notice("Debug runtime not started by the Debug app in this boot; exiting")
                return
            }
            #endif
            logs = try? RuntimeLogStore(root: RuntimeLogStore.directory(for: root))
            Platform.installNoOpSIGPIPEHandler()
            Platform.raiseOpenFileLimit()
            let identity = try RuntimeIdentity(executable: executable, dataRoot: root)
            let ctl = executable.deletingLastPathComponent().appendingPathComponent("chauffeurctl").path
            guard FileManager.default.isExecutableFile(atPath: ctl) else { throw ChauffeurError("missing_helper", "Install chauffeurctl beside ChauffeurRuntime", path: ctl) }
            var environment = ProcessInfo.processInfo.environment
            var loginEnvironmentLoaded = false
            // launchd has a minimal PATH. Query the user's login shell once;
            // per-child filtering still removes inherited profile/auth values.
            let shell = Platform.loginShell(environment: environment)
            // Shell sessions and helpers read SHELL from this environment.
            environment["SHELL"] = shell
            if let login = try? await ProcessRunner.run(shell, ["-lic", "/usr/bin/env -0"], timeout: 10), login.status == 0 {
                loginEnvironmentLoaded = true
                for entry in login.output.split(separator: "\0") {
                    let pair = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    if pair.count == 2, !pair[0].contains("\n") { environment[String(pair[0])] = String(pair[1]) }
                }
            }
            // launchd's PATH excludes common CLI installation directories. Keep
            // the user's ordering, but remain usable if shell startup fails.
            var searchPaths = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
            for path in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"] where !searchPaths.contains(path) { searchPaths.append(path) }
            environment["PATH"] = searchPaths.joined(separator: ":")
            // A custom data directory (fixtures, probes) keeps its checkouts inside it.
            let worktreeRoot = Paths.canonical(root.path) == Paths.canonical(Paths.applicationSupport.path) ? Paths.worktreeRoot : nil
            // Packaged runtimes require the signed owner; bare swift builds retain
            // the direct backend for development and isolated tests.
            let contents = executable.deletingLastPathComponent().deletingLastPathComponent()
            let sessionsApp: URL? = contents.lastPathComponent == "Contents"
                ? contents.appendingPathComponent("Library/ChauffeurSessions.app") : nil
            let runtime = try RuntimeCoordinator(root: root, worktreeRoot: worktreeRoot, ctlPath: ctl, environment: environment, logs: logs, id: runtimeID, identity: identity, sessionsApp: sessionsApp)
            if !loginEnvironmentLoaded { await runtime.record(ChauffeurError("login_environment_unavailable", "Could not load the login-shell environment. Using inherited environment and standard executable search paths; select full CLI paths if needed")) }
            let server = try IPCServer(root: root, runtime: runtime)
            try await runtime.start()
            server.start()
            // The LAN listener only opens when the user enabled remote access;
            // the real operation handlers replace the default dispatcher later.
            let hostName = Platform.hostDisplayName
            let terminals = await runtime.terminals
            let remoteOperations = RemoteOperationHandlers(runtime: runtime, root: root, hostName: hostName) { sessionID in
                await terminals.currentGeneration(sessionID: sessionID) != nil
            }
            await remoteOperations.reconcileAfterRestart()
            let remote = RemoteAccessService(root: root, runtime: runtime, dispatcher: remoteOperations, hostName: hostName)
            await runtime.attachRemoteAccess(remote)
            await remote.startIfEnabled()
            let recordedPort = (try? Data(contentsOf: root.appendingPathComponent("runtime/mcp-port.json"))).flatMap { try? JSONCoding.decode(Int.self, from: $0) }
            let reconcile = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { break }
                    do { try await runtime.reconcile() }
                    catch is CancellationError { break }
                    catch let error as ChauffeurError { await runtime.record(error) }
                    catch { await runtime.record(ChauffeurError("reconcile_failed", "Session reconciliation failed; it will retry.")) }
                }
            }
            let history = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(5)) } catch { break }
                    await runtime.maintainHistory()
                }
            }
            let repositories = Task {
                while !Task.isCancelled {
                    await runtime.reconcileWorktrees(onlyChanged: true)
                    do { try await Task.sleep(for: .seconds(5)) } catch { break }
                }
            }
            let notifications = Task { await NotificationHelper.maintain(runtime: runtime, executable: executable, root: root) }
            defer { reconcile.cancel(); history.cancel(); repositories.cancel(); notifications.cancel() }
            defer { _fixLifetime(server); _fixLifetime(remote) }
            try await MCPServer.run(runtime: runtime, port: port ?? recordedPort ?? 0)
        } catch {
            // Startup failures can happen before our socket or file store exists.
            // Keep the system log free of command output, paths, and user data.
            let code = DiagnosticCode.redacting((error as? ChauffeurError)?.code ?? "startup_failed").rawValue
            var entry = RuntimeLogEntry(.startupFailed, runtimeID: runtimeID); entry.code = DiagnosticCode(rawValue: code)
            logs?.append(entry)
            Logger(subsystem: "dev.chauffeur.runtime", category: "startup").error("Runtime startup failed: \(code, privacy: .public)")
            let text = "Chauffeur runtime failed to start [\(code)]"
            FileHandle.standardError.write(Data((text + "\n").utf8))
            exit(1)
        }
    }
}
