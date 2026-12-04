import Foundation
import Darwin
import ChauffeurRemoteProtocol

/// Decides whether an agent's request through the phone may reach a host under the user's sharing scope.
/// Under `privateAddresses`, IP literals must be private or link-local, `.local` names pass (multicast DNS
/// only answers on the local link), and any other name must resolve only to such addresses.
public enum NetworkAddressPolicy {
    /// Whether the IP literal is loopback, private (RFC 1918 / ULA) or link-local; `nil` when `host` is not an IP literal.
    public static func isPrivateLiteral(_ host: String) -> Bool? {
        let bare = stripped(host)
        var v4 = in_addr()
        if inet_pton(AF_INET, bare, &v4) == 1 {
            return isPrivate(ipv4: UInt32(bigEndian: v4.s_addr))
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, bare, &v6) == 1 {
            return isPrivate(ipv6: withUnsafeBytes(of: &v6) { Array($0) })
        }
        return nil
    }

    static func isPrivate(ipv4 address: UInt32) -> Bool {
        let a = address >> 24, b = (address >> 16) & 0xFF
        return a == 10 || a == 127 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168) || (a == 169 && b == 254)
    }

    static func isPrivate(ipv6 bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }               // ::1
        if bytes[0] & 0xFE == 0xFC { return true }                                                // fc00::/7
        if bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80 { return true }                            // fe80::/10
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {      // ::ffff:a.b.c.d
            return isPrivate(ipv4: UInt32(bytes[12]) << 24 | UInt32(bytes[13]) << 16 | UInt32(bytes[14]) << 8 | UInt32(bytes[15]))
        }
        return false
    }

    /// The reason a request to `url` is refused, or `nil` when it may go ahead.
    public static func refusal(for url: URL, scope: NetworkSharingScope,
                               resolve: @Sendable (String) async -> [String] = NetworkAddressPolicy.resolve) async -> RemoteError? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return RemoteError(code: "blocked_by_scope", message: "Only http and https requests can go through the iPhone")
        }
        guard let host = url.host, !host.isEmpty else {
            return RemoteError(code: "blocked_by_scope", message: "The URL has no host")
        }
        if scope == .anyAddress { return nil }
        if await isPrivateHost(host, resolve: resolve) { return nil }
        return RemoteError(code: "blocked_by_scope", message: "\(stripped(host)) is not a private address, and the iPhone only shares private addresses. The user can allow any address in the iPhone app's Settings")
    }

    public static func isPrivateHost(_ host: String, resolve: @Sendable (String) async -> [String] = NetworkAddressPolicy.resolve) async -> Bool {
        if let literal = isPrivateLiteral(host) { return literal }
        let name = stripped(host).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if name.hasSuffix(".local") { return true }
        let addresses = await resolve(name)
        return !addresses.isEmpty && addresses.allSatisfy { isPrivateLiteral($0) == true }
    }

    /// Numeric addresses `host` resolves to, or none when it does not resolve.
    @Sendable public static func resolve(_ host: String) async -> [String] {
        await Task.detached(priority: .userInitiated) { () -> [String] in
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            var list: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return [] }
            defer { freeaddrinfo(first) }
            var addresses: [String] = []
            var cursor: UnsafeMutablePointer<addrinfo>? = first
            while let entry = cursor {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if let address = entry.pointee.ai_addr,
                   getnameinfo(address, entry.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                    addresses.append(String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
                }
                cursor = entry.pointee.ai_next
            }
            return addresses
        }.value
    }

    /// Without IPv6 brackets or a zone such as `%en0`.
    private static func stripped(_ host: String) -> String {
        var bare = host
        if bare.hasPrefix("["), bare.hasSuffix("]") { bare = String(bare.dropFirst().dropLast()) }
        if let zone = bare.firstIndex(of: "%") { bare = String(bare[..<zone]) }
        return bare
    }
}
