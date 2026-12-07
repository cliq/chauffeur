import Foundation
import Testing
import ChauffeurRemoteProtocol
@testable import ChauffeurRuntimeKit

struct PhoneCookieJarTests {
    private let session = UUID()
    private let device = URL(string: "http://192.168.8.1/api/webserver/token")!

    private func setCookie(_ value: String) -> [HTTPHeaderField] { [HTTPHeaderField(name: "Set-Cookie", value: value)] }

    @Test func sendsBackACookieTheDeviceSet() throws {
        var jar = PhoneCookieJar()
        jar.store(setCookie("SessionID=abc123; path=/; HttpOnly;"), from: device, session: session)
        let header = try #require(jar.header(for: URL(string: "http://192.168.8.1/api/user/challenge_login")!, session: session))
        #expect(header.value == "SessionID=abc123" && header.names == ["SessionID"])
    }

    @Test func replacesARotatedCookieAndKeepsOthers() throws {
        var jar = PhoneCookieJar()
        jar.store([HTTPHeaderField(name: "Set-Cookie", value: "SessionID=old; path=/"), HTTPHeaderField(name: "set-cookie", value: "lang=en; path=/")],
                  from: device, session: session)
        jar.store(setCookie("SessionID=new; path=/; HttpOnly"), from: device, session: session)
        let header = try #require(jar.header(for: device, session: session))
        #expect(Set(header.value.components(separatedBy: "; ")) == ["SessionID=new", "lang=en"])
    }

    @Test func keepsSessionsAndHostsApart() {
        var jar = PhoneCookieJar()
        jar.store(setCookie("SessionID=abc; path=/"), from: device, session: session)
        #expect(jar.header(for: device, session: UUID()) == nil)
        #expect(jar.header(for: URL(string: "http://192.168.8.2/")!, session: session) == nil)
        // A host-only cookie does not reach subdomains; a Domain cookie does, and a site cannot set one for another site.
        jar.store(setCookie("a=1; path=/"), from: URL(string: "http://router.local/")!, session: session)
        jar.store(setCookie("b=2; Domain=router.local; path=/"), from: URL(string: "http://router.local/")!, session: session)
        jar.store(setCookie("c=3; Domain=elsewhere.local; path=/"), from: URL(string: "http://router.local/")!, session: session)
        #expect(jar.header(for: URL(string: "http://admin.router.local/")!, session: session)?.value == "b=2")
        #expect(jar.cookies(session: session).contains { $0.name == "c" } == false)
    }

    @Test func honoursPathSecureAndExpiry() {
        var jar = PhoneCookieJar()
        let now = Date()
        jar.store(setCookie("api=1; path=/api"), from: device, session: session, now: now)
        // A Secure cookie only comes from, and only goes back to, https.
        jar.store(setCookie("tls=1; path=/; Secure"), from: URL(string: "https://192.168.8.1/")!, session: session, now: now)
        jar.store(setCookie("old=1; path=/; Max-Age=60"), from: device, session: session, now: now)
        #expect(jar.header(for: URL(string: "http://192.168.8.1/html/home.html")!, session: session, now: now)?.value == "old=1")
        #expect(jar.header(for: URL(string: "http://192.168.8.1/apis")!, session: session, now: now)?.names == ["old"])
        #expect(jar.header(for: URL(string: "https://192.168.8.1/api/x")!, session: session, now: now)?.names.sorted() == ["api", "old", "tls"])
        #expect(jar.header(for: URL(string: "http://192.168.8.1/")!, session: session, now: now.addingTimeInterval(120)) == nil)
    }

    @Test func deletesACookieTheServerExpires() {
        var jar = PhoneCookieJar()
        jar.store(setCookie("SessionID=abc; path=/"), from: device, session: session)
        jar.store(setCookie("SessionID=; path=/; Max-Age=0"), from: device, session: session)
        #expect(jar.header(for: device, session: session) == nil)
    }

    @Test func resetClearsOnlyThatSession() {
        var jar = PhoneCookieJar()
        let other = UUID()
        jar.store(setCookie("a=1; path=/"), from: device, session: session)
        jar.store(setCookie("a=2; path=/"), from: device, session: other)
        jar.reset(session: session)
        #expect(jar.header(for: device, session: session) == nil && jar.header(for: device, session: other)?.value == "a=2")
    }
}

struct PhoneHTTPBodyFileNameTests {
    @Test(arguments: [
        ("http://192.168.8.1/js/main.js", "text/javascript", "main.js"),
        ("http://192.168.8.1/api/device/information", "text/xml", "information.xml"),
        ("http://192.168.8.1/", "text/html", "body.html"),
        ("http://192.168.8.1/a%20b?.png", "image/png", "a_b.png"),
        ("http://192.168.8.1/..", "", "body")
    ])
    func namesTheFileAfterTheURL(url: String, contentType: String, expected: String) {
        #expect(PhoneHTTPTool.fileName(sourceURL: url, contentType: contentType) == expected)
    }
}
