import Foundation
import Testing
@testable import ChauffeurCore

struct DebugServiceBootTests {
    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("debug-boot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    #if os(macOS)
    @Test func serviceStartedInThisBootMayRun() throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        #expect(DebugServiceBoot.current != nil)
        #expect(!DebugServiceBoot.startedThisBoot(dataRoot: root))
        try DebugServiceBoot.record(dataRoot: root)
        #expect(DebugServiceBoot.startedThisBoot(dataRoot: root))
    }

    @Test func serviceFromAnEarlierBootStaysDown() throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        try DebugServiceBoot.record(dataRoot: root)
        try Data("earlier-boot\n".utf8).write(to: DebugServiceBoot.marker(dataRoot: root))
        #expect(!DebugServiceBoot.startedThisBoot(dataRoot: root))
    }
    #endif
}
