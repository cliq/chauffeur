import Foundation
import Testing
import ChauffeurRemoteProtocol
@testable import ChauffeurRemoteClient

struct NetworkAddressPolicyTests {
    @Test(arguments: [
        ("10.1.2.3", true), ("172.16.0.1", true), ("172.31.255.255", true), ("172.32.0.1", false), ("192.168.1.10", true),
        ("169.254.10.1", true), ("127.0.0.1", true), ("8.8.8.8", false), ("100.64.0.1", false),
        ("::1", true), ("fe80::1", true), ("[fe80::1%25en0]", true), ("fd12:3456::1", true), ("2001:4860:4860::8888", false),
        ("::ffff:192.168.0.1", true), ("::ffff:8.8.8.8", false)
    ])
    func classifiesIPLiterals(host: String, isPrivate: Bool) {
        #expect(NetworkAddressPolicy.isPrivateLiteral(host) == isPrivate)
    }

    @Test func namesAreNotLiterals() {
        #expect(NetworkAddressPolicy.isPrivateLiteral("router.local") == nil)
        #expect(NetworkAddressPolicy.isPrivateLiteral("example.com") == nil)
    }

    @Test func privateScopeChecksWhereNamesResolve() async {
        let resolve: @Sendable (String) async -> [String] = { name in
            switch name {
            case "nas.home.arpa": ["192.168.1.5"]
            case "split.example": ["192.168.1.5", "93.184.216.34"]
            case "example.com": ["93.184.216.34"]
            default: []
            }
        }
        func refusal(_ url: String, _ scope: NetworkSharingScope = .privateAddresses) async -> String? {
            await NetworkAddressPolicy.refusal(for: URL(string: url)!, scope: scope, resolve: resolve)?.code
        }
        #expect(await refusal("http://192.168.1.1/") == nil)
        #expect(await refusal("https://printer.local./status") == nil)
        #expect(await refusal("http://nas.home.arpa:5000/") == nil)
        #expect(await refusal("http://8.8.8.8/") == "blocked_by_scope")
        #expect(await refusal("http://example.com/") == "blocked_by_scope")
        // Every address must be private, and a name that doesn't resolve is refused.
        #expect(await refusal("http://split.example/") == "blocked_by_scope")
        #expect(await refusal("http://nowhere.invalid/") == "blocked_by_scope")
        #expect(await refusal("http://example.com/", .anyAddress) == nil)
        #expect(await refusal("ftp://192.168.1.1/", .anyAddress) == "blocked_by_scope")
    }

    @Test func sharingTurnsItselfOffAtItsExpiry() {
        let now = Date()
        #expect(NetworkSharingSettings(enabled: true, expiresAt: now.addingTimeInterval(60)).isActive(at: now))
        #expect(!NetworkSharingSettings(enabled: true, expiresAt: now.addingTimeInterval(-1)).isActive(at: now))
        #expect(NetworkSharingSettings(enabled: true).isActive(at: now))
        #expect(!NetworkSharingSettings(enabled: false).state(at: now).enabled)
        #expect(NetworkSharingSettings(enabled: true, scope: .anyAddress).state(at: now) == NetworkSharingState(enabled: true, scope: .anyAddress))
    }
}
