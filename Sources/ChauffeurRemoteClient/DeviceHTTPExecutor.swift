import Foundation
import ChauffeurRemoteProtocol

/// Makes an agent's HTTP request on the phone's network. No cookies, cache or stored credentials; the
/// sharing scope is checked before sending and again on every redirect.
public enum DeviceHTTPExecutor {
    public static func perform(_ request: DeviceHTTPRequest, scope: NetworkSharingScope,
                               resolve: @escaping @Sendable (String) async -> [String] = NetworkAddressPolicy.resolve) async -> DeviceHTTPAnswer {
        func failure(_ code: String, _ message: String) -> DeviceHTTPAnswer {
            DeviceHTTPAnswer(requestID: request.id, error: RemoteError(code: code, message: message))
        }
        guard let url = URL(string: request.url) else { return failure("invalid_url", "The URL is not valid") }
        if let refusal = await NetworkAddressPolicy.refusal(for: url, scope: scope, resolve: resolve) {
            return DeviceHTTPAnswer(requestID: request.id, error: refusal)
        }
        let timeout = TimeInterval(min(max(request.timeoutSeconds, 1), DeviceHTTPRequest.maxTimeoutSeconds))
        var urlRequest = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        urlRequest.httpMethod = request.method
        urlRequest.httpShouldHandleCookies = false
        for header in request.headers { urlRequest.addValue(header.value, forHTTPHeaderField: header.name) }
        urlRequest.httpBody = request.body

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let delegate = TaskDelegate(scope: scope, allowInsecureTLS: request.allowInsecureTLS, resolve: resolve)
        do {
            let (bytes, response) = try await session.bytes(for: urlRequest, delegate: delegate)
            var body = Data()
            var truncated = false
            let expected = response.expectedContentLength
            if expected > 0 { body.reserveCapacity(Int(min(expected, Int64(DeviceHTTPResponse.maxBodyBytes)))) }
            for try await byte in bytes {
                guard body.count < DeviceHTTPResponse.maxBodyBytes else { truncated = true; break }
                body.append(byte)
            }
            if let refusal = delegate.refusal { return DeviceHTTPAnswer(requestID: request.id, error: refusal) }
            guard let http = response as? HTTPURLResponse else { return failure("network", "The response was not HTTP") }
            let headers = http.allHeaderFields.compactMap { key, value -> HTTPHeaderField? in
                guard let name = key as? String else { return nil }
                return HTTPHeaderField(name: name, value: "\(value)")
            }.sorted { $0.name.lowercased() < $1.name.lowercased() }
            return DeviceHTTPAnswer(requestID: request.id, response: DeviceHTTPResponse(
                status: http.statusCode, url: http.url?.absoluteString ?? request.url, headers: headers, body: body, truncated: truncated))
        } catch {
            if let refusal = delegate.refusal { return DeviceHTTPAnswer(requestID: request.id, error: refusal) }
            if let urlError = error as? URLError, urlError.code == .timedOut {
                return failure("timeout", "The request timed out after \(Int(timeout)) seconds")
            }
            return failure("network", error.localizedDescription)
        }
    }

    private final class TaskDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let scope: NetworkSharingScope
        let allowInsecureTLS: Bool
        let resolve: @Sendable (String) async -> [String]
        private let lock = NSLock()
        private var storedRefusal: RemoteError?

        var refusal: RemoteError? { lock.withLock { storedRefusal } }

        init(scope: NetworkSharingScope, allowInsecureTLS: Bool, resolve: @escaping @Sendable (String) async -> [String]) {
            self.scope = scope; self.allowInsecureTLS = allowInsecureTLS; self.resolve = resolve
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard let url = request.url else { return nil }
            if let refusal = await NetworkAddressPolicy.refusal(for: url, scope: scope, resolve: resolve) {
                lock.withLock { storedRefusal = RemoteError(code: refusal.code, message: "Redirected to \(url.absoluteString): \(refusal.message)") }
                task.cancel()
                return nil
            }
            return request
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async
            -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
                  allowInsecureTLS, let trust = challenge.protectionSpace.serverTrust,
                  await NetworkAddressPolicy.isPrivateHost(challenge.protectionSpace.host, resolve: resolve) else {
                return (.performDefaultHandling, nil)
            }
            return (.useCredential, URLCredential(trust: trust))
        }
    }
}
