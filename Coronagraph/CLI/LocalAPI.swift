import Darwin
import Foundation

enum LocalAPI {
    private static let maximumHeaderBytes = 16_384
    static var defaultPath: String {
        FileManager.default.temporaryDirectory.appending(path: "pulseatlas.sock").path
    }

    struct InUse: LocalizedError {
        let path: String
        var errorDescription: String? { "An API server is already using \(path)." }
    }

    struct Request {
        let endpoint: QueryEndpoint
        let options: [String: String]
    }

    private enum HTTPError: Error {
        case badRequest, notFound, methodNotAllowed

        var status: String {
            switch self {
            case .badRequest: "400 Bad Request"
            case .notFound: "404 Not Found"
            case .methodNotAllowed: "405 Method Not Allowed"
            }
        }
    }

    static func parse(_ header: String) throws -> Request {
        guard let first = header.components(separatedBy: "\r\n").first else { throw HTTPError.badRequest }
        let parts = first.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else {
            throw HTTPError.badRequest
        }
        guard parts[0] == "GET" else { throw HTTPError.methodNotAllowed }
        let target = String(parts[1])
        guard target.hasPrefix("/"), !target.hasPrefix("//"),
              let url = URLComponents(string: target), url.fragment == nil else { throw HTTPError.badRequest }
        let prefix = "/v1/"
        guard url.path.hasPrefix(prefix),
              let endpoint = QueryEndpoint(rawValue: String(url.path.dropFirst(prefix.count))) else {
            throw HTTPError.notFound
        }
        var options: [String: String] = [:]
        for item in url.queryItems ?? [] {
            guard let value = item.value, options[item.name] == nil else { throw HTTPError.badRequest }
            options[item.name] = value
        }
        return Request(endpoint: endpoint, options: options)
    }

    final class Server: @unchecked Sendable {
        private let source: DispatchSourceRead
        private let cleanup: @Sendable () -> Void

        init(path: String = LocalAPI.defaultPath, service: QueryService) throws {
            var address = sockaddr_un()
            let pathBytes = Array(path.utf8CString)
            guard path.hasPrefix("/"), !path.utf8.contains(0),
                  pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
                throw QueryError(message: "Socket path must be an absolute path that fits a Unix socket address.")
            }
            address.sun_family = sa_family_t(AF_UNIX)
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            withUnsafeMutableBytes(of: &address.sun_path) { bytes in
                pathBytes.withUnsafeBytes { bytes.copyBytes(from: $0) }
            }

            let lock = open(path + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard lock >= 0 else { throw QueryError(message: "Cannot open the API socket lock.") }
            var started = false
            defer { if !started { close(lock) } }
            var lockInfo = stat()
            guard fstat(lock, &lockInfo) == 0, lockInfo.st_uid == getuid(),
                  lockInfo.st_mode & S_IFMT == S_IFREG else {
                throw QueryError(message: "Invalid API socket lock.")
            }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw InUse(path: path) }

            let server = socket(AF_UNIX, SOCK_STREAM, 0)
            guard server >= 0 else { throw QueryError(message: "Cannot create Unix socket.") }
            defer { if !started { close(server) } }
            guard fcntl(server, F_SETFD, FD_CLOEXEC) == 0,
                  fcntl(server, F_SETFL, O_NONBLOCK) == 0 else {
                throw QueryError(message: "Cannot configure the Unix socket.")
            }
            func bindAddress() -> Int32 {
                withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
            }
            if bindAddress() != 0 {
                guard errno == EADDRINUSE else {
                    throw QueryError(message: "Cannot bind the Unix socket: \(String(cString: strerror(errno))).")
                }
                try LocalAPI.removeStaleSocket(path: path, address: &address)
                guard bindAddress() == 0 else { throw InUse(path: path) }
            }
            var identity = stat()
            guard lstat(path, &identity) == 0 else { throw QueryError(message: "Cannot identify the bound socket.") }
            let device = identity.st_dev
            let inode = identity.st_ino
            let cleanup: @Sendable () -> Void = {
                var current = stat()
                if lstat(path, &current) == 0, current.st_dev == device, current.st_ino == inode {
                    _ = unlink(path)
                }
            }
            defer { if !started { cleanup() } }
            guard chmod(path, 0o600) == 0, listen(server, 8) == 0 else {
                throw QueryError(message: "Cannot listen on the Unix socket.")
            }

            // The listener sleeps until a client connects, without occupying the main thread or a Swift worker.
            let source = DispatchSource.makeReadSource(fileDescriptor: server,
                queue: DispatchQueue(label: "com.yoonshi.PulseAtlas.api", qos: .utility))
            source.setEventHandler {
                let client = accept(server, nil, nil)
                guard client >= 0 else { return }
                guard fcntl(client, F_SETFD, FD_CLOEXEC) == 0,
                      fcntl(client, F_SETFL, 0) == 0 else {
                    close(client)
                    return
                }
                let finished = DispatchSemaphore(value: 0)
                Task.detached(priority: .utility) {
                    defer { close(client); finished.signal() }
                    await LocalAPI.handle(client, service: service)
                }
                finished.wait()
            }
            source.setCancelHandler { cleanup(); close(server); close(lock) }
            self.source = source
            self.cleanup = cleanup
            started = true
            source.resume()
        }

        func stop() {
            cleanup()
            source.cancel()
        }

        deinit { stop() }
    }

    private static func removeStaleSocket(path: String, address: inout sockaddr_un) throws {
        var previous = stat()
        guard lstat(path, &previous) == 0, previous.st_uid == getuid(),
              previous.st_mode & S_IFMT == S_IFSOCK else {
            throw QueryError(message: "The API socket path is occupied by another file.")
        }
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        guard probe >= 0 else { throw InUse(path: path) }
        defer { close(probe) }
        guard fcntl(probe, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(probe, F_SETFL, O_NONBLOCK) == 0 else { throw InUse(path: path) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected != 0, errno == ECONNREFUSED else { throw InUse(path: path) }
        var current = stat()
        guard lstat(path, &current) == 0, current.st_dev == previous.st_dev,
              current.st_ino == previous.st_ino, unlink(path) == 0 else {
            throw InUse(path: path)
        }
    }

    private static func handle(_ client: Int32, service: QueryService) async {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { return }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var enabled: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        do {
            let request = try parse(readHeader(client))
            let data = try await service.query(endpoint: request.endpoint, options: request.options)
            respond(client, status: "200 OK", data: data)
        } catch let error as HTTPError {
            respond(client, status: error.status, data: errorBody(error.status))
        } catch let error as QueryError {
            respond(client, status: error.serviceUnavailable ? "503 Service Unavailable" : "400 Bad Request",
                    data: errorBody(error.message))
        } catch {
            respond(client, status: "500 Internal Server Error", data: errorBody("History query failed."))
        }
    }

    private static func readHeader(_ client: Int32) throws -> String {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let delimiter = Data("\r\n\r\n".utf8)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while data.count < maximumHeaderBytes, ContinuousClock.now < deadline {
            let count = recv(client, &buffer, min(buffer.count, maximumHeaderBytes - data.count), 0)
            guard count > 0 else { throw HTTPError.badRequest }
            data.append(contentsOf: buffer.prefix(count))
            if let end = data.range(of: delimiter),
               let header = String(data: data[..<end.lowerBound], encoding: .utf8) {
                return header
            }
        }
        throw HTTPError.badRequest
    }

    private static func errorBody(_ message: String) -> Data {
        (try? QueryService.encode(["error": message])) ?? Data("{}".utf8)
    }

    private static func respond(_ client: Int32, status: String, data: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(data.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"
        let response = Data(header.utf8) + data
        response.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var sent = 0
            while sent < bytes.count {
                let count = send(client, base.advanced(by: sent), bytes.count - sent, 0)
                guard count > 0 else { return }
                sent += count
            }
        }
    }
}
