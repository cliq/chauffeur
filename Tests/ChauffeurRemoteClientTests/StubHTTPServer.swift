import Foundation
import Darwin

/// A one-request-per-connection HTTP server on 127.0.0.1 for tests. `respond` gets the request line,
/// such as `GET /path HTTP/1.1`, and returns the status, headers and body to send.
final class StubHTTPServer: @unchecked Sendable {
    struct Reply {
        var status: Int
        var headers: [String: String] = [:]
        var body = Data()
    }

    let port: Int
    private let socketFD: Int32
    private let lock = NSLock()
    private var requestLines: [String] = []
    private var stopped = false

    var requests: [String] { lock.withLock { requestLines } }

    init(respond: @escaping @Sendable (String) -> Reply) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(fd, 16) == 0 else { close(fd); throw POSIXError(.EADDRINUSE) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        port = Int(UInt16(bigEndian: address.sin_port))
        socketFD = fd
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                var buffer = [UInt8](repeating: 0, count: 65_536)
                let count = recv(client, &buffer, buffer.count, 0)
                let request = count > 0 ? String(decoding: buffer[0..<count], as: UTF8.self) : ""
                let line = request.components(separatedBy: "\r\n").first ?? ""
                self?.lock.withLock { self?.requestLines.append(line) }
                let reply = respond(line)
                var head = "HTTP/1.1 \(reply.status) Stub\r\nContent-Length: \(reply.body.count)\r\nConnection: close\r\n"
                for (name, value) in reply.headers { head += "\(name): \(value)\r\n" }
                let data = Data((head + "\r\n").utf8) + reply.body
                data.withUnsafeBytes { raw in
                    var offset = 0
                    while offset < raw.count {
                        let sent = send(client, raw.baseAddress! + offset, raw.count - offset, 0)
                        if sent <= 0 { break }
                        offset += sent
                    }
                }
                close(client)
            }
        }
    }

    func stop() {
        guard lock.withLock({ () -> Bool in defer { stopped = true }; return !stopped }) else { return }
        shutdown(socketFD, SHUT_RDWR)
        close(socketFD)
    }

    deinit { stop() }
}
