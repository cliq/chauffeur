import Foundation
import Testing
import ChauffeurRemoteProtocol

struct SessionHandoffTests {
    @Test func userInfoRoundTripsTheSessionTitleAndHost() {
        let handoff = SessionHandoff(link: SessionLink(projectID: UUID(), sessionID: UUID()), title: "Review fixes", hostName: "Studio")
        let info: [AnyHashable: Any] = handoff.userInfo(scheme: "chauffeur")
        #expect(SessionHandoff(userInfo: info, scheme: "chauffeur") == handoff)
    }

    @Test func aMissingHostNameStaysMissing() {
        let handoff = SessionHandoff(link: SessionLink(projectID: UUID(), sessionID: UUID()), title: "Shell", hostName: nil)
        #expect(SessionHandoff(userInfo: handoff.userInfo(scheme: "chauffeur"), scheme: "chauffeur")?.hostName == nil)
    }

    @Test func anotherBuildsSchemeOrAMalformedLinkIsRefused() {
        let handoff = SessionHandoff(link: SessionLink(projectID: UUID(), sessionID: UUID()), title: "Agent", hostName: "Studio")
        #expect(SessionHandoff(userInfo: handoff.userInfo(scheme: "chauffeur-debug"), scheme: "chauffeur") == nil)
        #expect(SessionHandoff(userInfo: ["link": "chauffeur://session/not-a-uuid/also-not"], scheme: "chauffeur") == nil)
        #expect(SessionHandoff(userInfo: ["link": 42], scheme: "chauffeur") == nil)
        #expect(SessionHandoff(userInfo: nil, scheme: "chauffeur") == nil)
    }
}
