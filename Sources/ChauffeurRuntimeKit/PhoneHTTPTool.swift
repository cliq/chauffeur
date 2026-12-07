import Foundation
import ChauffeurCore
import ChauffeurRemoteProtocol

/// Turns `chauffeur_phone_http` arguments into a request for the phone, and the phone's response into
/// the tool's result. Large or binary bodies go to a file so they don't flood the agent's context.
enum PhoneHTTPTool {
    static let defaultInlineBytes = 32_768
    /// Seconds the Mac waits beyond the request's own timeout for the phone's answer to arrive.
    static let answerMargin = 5
    static let bodyRetention: TimeInterval = 24 * 60 * 60

    static func request(arguments: JSONValue, sessionID: UUID, sessionTitle: String?) throws -> DeviceHTTPRequest {
        let url = try arguments.requiredString("url").trimmingCharacters(in: .whitespaces)
        guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(), scheme == "http" || scheme == "https",
              parsed.host?.isEmpty == false else {
            throw ChauffeurError("invalid_argument", "url must be an absolute http or https URL")
        }
        let method = (arguments["method"].string ?? "GET").trimmingCharacters(in: .whitespaces).uppercased()
        guard !method.isEmpty, method.unicodeScalars.allSatisfy({ CharacterSet.uppercaseLetters.contains($0) || $0 == "-" }) else {
            throw ChauffeurError("invalid_argument", "method must be an HTTP method such as GET or POST")
        }
        let headers = try arguments["headers"].array.compactMap(\.string).map { line -> HTTPHeaderField in
            guard let colon = line.firstIndex(of: ":") else {
                throw ChauffeurError("invalid_argument", "Each header must be \"Name: value\"")
            }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.contains(where: \.isWhitespace) else {
                throw ChauffeurError("invalid_argument", "Header names cannot be empty or contain spaces")
            }
            return HTTPHeaderField(name: name, value: line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        var body: Data?
        switch (arguments["body"].string, arguments["bodyBase64"].string) {
        case (.some, .some):
            throw ChauffeurError("invalid_argument", "Pass body or bodyBase64, not both")
        case (.some(let text), nil):
            body = Data(text.utf8)
        case (nil, .some(let encoded)):
            guard let data = Data(base64Encoded: encoded) else { throw ChauffeurError("invalid_argument", "bodyBase64 is not valid base64") }
            body = data
        case (nil, nil):
            break
        }
        if let body, body.count > DeviceHTTPRequest.maxBodyBytes {
            throw ChauffeurError("invalid_argument", "The request body is larger than \(DeviceHTTPRequest.maxBodyBytes / 1_048_576) MB")
        }
        return DeviceHTTPRequest(sessionID: sessionID, sessionTitle: sessionTitle, method: method, url: url, headers: headers, body: body,
                                 timeoutSeconds: arguments["timeoutSeconds"].int ?? DeviceHTTPRequest.defaultTimeoutSeconds,
                                 allowInsecureTLS: arguments["allowInsecureTLS"].bool ?? false)
    }

    static func result(_ response: DeviceHTTPResponse, requestID: UUID, maxBytes: Int,
                       folder: URL = FileManager.default.temporaryDirectory.appendingPathComponent("chauffeur-phone-http", isDirectory: true)) throws -> JSONValue {
        let contentType = response.headers.first { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value ?? ""
        var fields: [String: JSONValue] = [
            "status": .number(Double(response.status)),
            "url": .string(response.url),
            "headers": .array(response.headers.map { .string("\($0.name): \($0.value)") }),
            "contentType": .string(contentType),
            "byteCount": .number(Double(response.body.count)),
            "truncated": .bool(response.truncated)
        ]
        if response.body.count <= maxBytes, !isBinary(contentType), let text = String(data: response.body, encoding: .utf8) {
            fields["body"] = .string(text)
        } else {
            let url = try save(response.body, requestID: requestID, sourceURL: response.url, contentType: contentType, folder: folder)
            fields["bodyPath"] = .string(url.path)
            fields["note"] = .string("The \(response.body.count)-byte body was saved to bodyPath instead of being returned inline.")
        }
        return .object(fields)
    }

    static func isBinary(_ contentType: String) -> Bool {
        let type = contentType.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        return ["image/", "audio/", "video/", "font/"].contains { type.hasPrefix($0) }
            || ["application/octet-stream", "application/pdf", "application/zip", "application/gzip"].contains(type)
    }

    /// Saves a body readable only by this user, in its own folder, and removes bodies older than a day.
    private static func save(_ body: Data, requestID: UUID, sourceURL: String, contentType: String, folder: URL) throws -> URL {
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let cutoff = Date().addingTimeInterval(-bodyRetention)
        for item in (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            if let modified = try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, modified < cutoff {
                try? manager.removeItem(at: item)
            }
        }
        let directory = folder.appendingPathComponent(requestID.uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent(fileName(sourceURL: sourceURL, contentType: contentType))
        guard manager.createFile(atPath: url.path, contents: body, attributes: [.posixPermissions: 0o600]) else {
            throw ChauffeurError("phone_body_unsaved", "The response body could not be saved on this host", path: url.path)
        }
        return url
    }

    /// The URL's last path component, so bulk downloads stay recognisable, or "body" when it has none.
    static func fileName(sourceURL: String, contentType: String) -> String {
        let last = URL(string: sourceURL)?.lastPathComponent ?? ""
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        var name = String(String.UnicodeScalarView(last.unicodeScalars.map { allowed.contains($0) ? $0 : "_" }).prefix(100))
        if name.isEmpty || name == "/" || name.allSatisfy({ $0 == "." || $0 == "_" }) { name = "body" }
        if !name.contains(".") { name += fileExtension(contentType) }
        return name
    }

    private static func fileExtension(_ contentType: String) -> String {
        let type = contentType.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        let known = ["application/json": ".json", "text/html": ".html", "text/plain": ".txt", "text/csv": ".csv", "application/xml": ".xml", "text/xml": ".xml",
                     "image/png": ".png", "image/jpeg": ".jpg", "image/gif": ".gif", "image/webp": ".webp", "application/pdf": ".pdf"]
        return known[type] ?? ""
    }
}
