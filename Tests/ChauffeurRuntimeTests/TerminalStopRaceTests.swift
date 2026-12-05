import Foundation
import Testing
import ChauffeurCore
@testable import ChauffeurRuntimeKit

struct TerminalStopRaceTests {
    @Test func realDeadPaneWithoutProcessIDCanBeStopped() async throws {
        let root = URL(fileURLWithPath: Paths.canonical("/tmp")).appendingPathComponent("ch-real-stop-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let socket = root.appendingPathComponent("tmux.sock").path
        let environment = ProcessInfo.processInfo.environment
        let executable = try Paths.executable("tmux", environment: environment)
        func tmux(_ arguments: [String]) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["-S", socket, "-f", "/dev/null"] + arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        defer {
            _ = try? tmux(["kill-server"])
            try? FileManager.default.removeItem(at: root)
        }
        let sessionID = UUID()
        #expect(try tmux(["new-session", "-d", "-s", sessionID.uuidString, "sleep 1"]) == 0)
        #expect(try tmux(["set-option", "-w", "-t", sessionID.uuidString, "remain-on-exit", "on"]) == 0)
        let host = try TmuxHost(runtimeDirectory: root, ctlPath: "/bin/false", environment: environment)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if try await host.inventory().first?.dead == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let pane = try #require(try await host.inventory().first)
        #expect(pane.dead)
        #expect(pane.processID == 0)
        try await host.stop(sessionID: sessionID, force: false)
        #expect(try await host.inventory().isEmpty)
    }

    @Test func deadPaneWithoutProcessIDCanBeStopped() async throws {
        let fixture = try StopRaceFixture(disappears: true, dead: true, emptyPID: true)
        defer { fixture.cleanup() }
        let pane = try #require(try await fixture.host.inventory().first)
        #expect(pane.dead)
        #expect(pane.processID == 0)
        try await fixture.host.stop(sessionID: fixture.sessionID, force: false)
        #expect(FileManager.default.fileExists(atPath: fixture.marker.path))
        #expect(try await fixture.host.inventory().isEmpty)
    }

    @Test func livePaneWithoutProcessIDIsRejected() async throws {
        let fixture = try StopRaceFixture(disappears: false, emptyPID: true)
        defer { fixture.cleanup() }
        await #expect(throws: ChauffeurError.self) {
            _ = try await fixture.host.inventory()
        }
    }

    @Test(arguments: [false, true])
    func disappearingSessionDuringStopIsAlreadyClosed(force: Bool) async throws {
        let fixture = try StopRaceFixture(disappears: true, dead: !force)
        defer { fixture.cleanup() }
        try await fixture.host.stop(sessionID: fixture.sessionID, force: force)
        #expect(FileManager.default.fileExists(atPath: fixture.marker.path))
        #expect(try await fixture.host.inventory().isEmpty)
        // Repeating close after retirement is also harmless.
        try await fixture.host.stop(sessionID: fixture.sessionID, force: true)
    }

    @Test func failedStopStillReportsAnExistingSession() async throws {
        let fixture = try StopRaceFixture(disappears: false)
        defer { fixture.cleanup() }
        await #expect(throws: ChauffeurError.self) {
            try await fixture.host.stop(sessionID: fixture.sessionID, force: true)
        }
        #expect(try await fixture.host.inventory().count == 1)
    }
}

private struct StopRaceFixture {
    let root: URL
    let marker: URL
    let sessionID: UUID
    let host: TmuxHost

    init(disappears: Bool, dead: Bool = false, emptyPID: Bool = false) throws {
        root = URL(fileURLWithPath: Paths.canonical("/tmp")).appendingPathComponent("ch-stop-\(UUID())")
        marker = root.appendingPathComponent("stopped")
        sessionID = UUID()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let executable = root.appendingPathComponent("tmux")
        // Model the interleaving deterministically: inventory sees a pane,
        // another actor retires it, then kill-session returns not found.
        let script = """
        #!/bin/sh
        case "$6" in
          list-panes)
            if [ "\(disappears)" = "false" ] || [ ! -f '\(marker.path)' ]; then
              printf '%s\\n' '\(sessionID.uuidString)|%0|\(emptyPID ? "" : "1234")|\(dead ? "1|0" : "0|")||0||'
            fi
            ;;
          kill-session)
            touch '\(marker.path)'
            echo "can't find session" >&2
            exit 1
            ;;
          *) exit 2 ;;
        esac
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        host = try TmuxHost(runtimeDirectory: root, ctlPath: "/bin/false", environment: ["PATH": "\(root.path):/usr/bin:/bin"])
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}
