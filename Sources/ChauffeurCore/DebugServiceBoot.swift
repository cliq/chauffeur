import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Debug builds keep their background service to the boot in which the Debug app
/// last started it. Its LaunchAgent stays registered across reboots, so launchd
/// starts it at login; the runtime then finds a stale marker and exits cleanly.
public enum DebugServiceBoot {
    public static func marker(dataRoot: URL) -> URL {
        dataRoot.appendingPathComponent("runtime/debug-boot-session")
    }

    /// This boot's identifier, or nil where the system does not provide one.
    public static var current: String? {
        #if os(macOS)
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return nil }
        let value = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return value.isEmpty ? nil : value
        #else
        return nil
        #endif
    }

    /// Records that the Debug app started the service in this boot.
    public static func record(dataRoot: URL) throws {
        guard let current else { return }
        let url = marker(dataRoot: dataRoot)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data(current.utf8).write(to: url, options: .atomic)
    }

    /// Whether the Debug app started the service in this boot. Without a boot
    /// identifier the service is allowed to run.
    public static func startedThisBoot(dataRoot: URL) -> Bool {
        guard let current else { return true }
        guard let recorded = try? String(contentsOf: marker(dataRoot: dataRoot), encoding: .utf8) else { return false }
        return recorded.trimmingCharacters(in: .whitespacesAndNewlines) == current
    }
}
