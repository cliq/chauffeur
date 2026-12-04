import Foundation
import Testing
import ChauffeurRemoteProtocol
@testable import ChauffeurRemoteClient

struct DeviceHTTPExecutorTests {
    private func request(_ url: String, method: String = "GET", headers: [HTTPHeaderField] = [], body: Data? = nil) -> DeviceHTTPRequest {
        DeviceHTTPRequest(sessionID: UUID(), method: method, url: url, headers: headers, body: body, timeoutSeconds: 5)
    }

    @Test func makesTheRequestAndReturnsTheResponse() async throws {
        let server = try StubHTTPServer { line in
            StubHTTPServer.Reply(status: line.hasPrefix("POST /api") ? 201 : 404, headers: ["Content-Type": "application/json"], body: Data(#"{"ok":true}"#.utf8))
        }
        defer { server.stop() }
        let sent = request("http://127.0.0.1:\(server.port)/api?x=1", method: "POST", headers: [HTTPHeaderField(name: "X-Key", value: "1")], body: Data("ping".utf8))
        let answer = await DeviceHTTPExecutor.perform(sent, scope: .privateAddresses)
        let response = try #require(answer.response, "\(String(describing: answer.error))")
        #expect(answer.requestID == sent.id && response.status == 201 && response.body == Data(#"{"ok":true}"#.utf8) && !response.truncated)
        #expect(response.headers.contains(HTTPHeaderField(name: "Content-Type", value: "application/json")))
        #expect(server.requests == ["POST /api?x=1 HTTP/1.1"])
    }

    @Test func refusesAPublicAddressBeforeSending() async {
        let answer = await DeviceHTTPExecutor.perform(request("http://203.0.113.9/"), scope: .privateAddresses)
        #expect(answer.response == nil && answer.error?.code == "blocked_by_scope")
    }

    @Test func refusesARedirectOutOfScope() async throws {
        let server = try StubHTTPServer { _ in StubHTTPServer.Reply(status: 302, headers: ["Location": "http://203.0.113.9/elsewhere"]) }
        defer { server.stop() }
        let answer = await DeviceHTTPExecutor.perform(request("http://127.0.0.1:\(server.port)/start"), scope: .privateAddresses)
        #expect(answer.response == nil && answer.error?.code == "blocked_by_scope")
        #expect(answer.error?.message.contains("203.0.113.9") == true)
    }

    @Test func truncatesLargeBodies() async throws {
        let size = DeviceHTTPResponse.maxBodyBytes + 1000
        let server = try StubHTTPServer { _ in StubHTTPServer.Reply(status: 200, headers: ["Content-Type": "application/octet-stream"], body: Data(repeating: 7, count: size)) }
        defer { server.stop() }
        let answer = await DeviceHTTPExecutor.perform(request("http://127.0.0.1:\(server.port)/big"), scope: .privateAddresses)
        let response = try #require(answer.response)
        #expect(response.truncated && response.body.count == DeviceHTTPResponse.maxBodyBytes)
    }

    @Test func reportsAnUnreachableHost() async throws {
        let server = try StubHTTPServer { _ in StubHTTPServer.Reply(status: 200) }
        let port = server.port
        server.stop()
        let answer = await DeviceHTTPExecutor.perform(request("http://127.0.0.1:\(port)/"), scope: .privateAddresses)
        #expect(answer.response == nil && answer.error?.code == "network")
    }
}
