import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import ChauffeurRemoteProtocol

/// Cookies set by responses to a session's `chauffeur_phone_http` calls, kept on this host for that session
/// and sent with its later requests, so a device's login session survives between calls. The phone stays
/// stateless: it still makes each request without cookies of its own.
struct PhoneCookieJar {
    struct Cookie: Equatable {
        var name: String
        var value: String
        /// Lowercased, without a leading dot.
        var domain: String
        /// True when the response named no Domain, so only that exact host gets the cookie back.
        var hostOnly: Bool
        var path: String
        var secure: Bool
        var expires: Date?
    }

    static let maxCookiesPerSession = 100
    private var cookies: [UUID: [Cookie]] = [:]

    mutating func reset(session: UUID) { cookies[session] = nil }

    func cookies(session: UUID) -> [Cookie] { cookies[session] ?? [] }

    /// The `Cookie` header value for a request from this session, or nil when no stored cookie matches.
    func header(for url: URL, session: UUID, now: Date = Date()) -> (value: String, names: [String])? {
        guard let host = url.host?.lowercased() else { return nil }
        let path = url.path.isEmpty ? "/" : url.path
        let https = url.scheme?.lowercased() == "https"
        let matching = (cookies[session] ?? []).filter { cookie in
            (cookie.expires.map { $0 > now } ?? true)
                && (!cookie.secure || https)
                && Self.domainMatches(host: host, cookie: cookie)
                && Self.pathMatches(path, cookiePath: cookie.path)
        }.sorted { $0.path.count > $1.path.count }
        guard !matching.isEmpty else { return nil }
        return (matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), matching.map(\.name))
    }

    /// Stores the `Set-Cookie` headers of a response to `url`, replacing cookies with the same name, domain and
    /// path; one that has already expired (such as `Max-Age=0`) deletes the stored cookie instead.
    mutating func store(_ headers: [HTTPHeaderField], from url: URL, session: UUID, now: Date = Date()) {
        guard let host = url.host?.lowercased() else { return }
        let lines = headers.filter { $0.name.caseInsensitiveCompare("Set-Cookie") == .orderedSame }.map(\.value)
        guard !lines.isEmpty else { return }
        var stored = cookies[session] ?? []
        for line in lines {
            for parsed in HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": line], for: url) {
                let explicitDomain = parsed.domain.hasPrefix(".")
                var domain = parsed.domain.lowercased()
                if domain.hasPrefix(".") { domain.removeFirst() }
                // A response may not set cookies for another site.
                guard host == domain || host.hasSuffix("." + domain) else { continue }
                let cookie = Cookie(name: parsed.name, value: parsed.value, domain: domain, hostOnly: !explicitDomain,
                                    path: parsed.path.isEmpty ? "/" : parsed.path, secure: parsed.isSecure, expires: parsed.expiresDate)
                stored.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
                if cookie.expires.map({ $0 > now }) ?? true { stored.append(cookie) }
            }
        }
        stored.removeAll { $0.expires.map { $0 <= now } ?? false }
        cookies[session] = stored.suffix(Self.maxCookiesPerSession)
    }

    private static func domainMatches(host: String, cookie: Cookie) -> Bool {
        cookie.hostOnly ? host == cookie.domain : host == cookie.domain || host.hasSuffix("." + cookie.domain)
    }

    private static func pathMatches(_ path: String, cookiePath: String) -> Bool {
        guard path.hasPrefix(cookiePath) else { return false }
        return path.count == cookiePath.count || cookiePath.hasSuffix("/") || path.dropFirst(cookiePath.count).hasPrefix("/")
    }
}
