import Darwin
import Foundation

struct ProxyConfiguration: Equatable, Sendable {
    enum Mode: String, CaseIterable, Identifiable {
        case automatic, loopback, off

        var id: Self { self }

        var title: String {
            switch self {
            case .automatic: L10n.text("自动识别")
            case .loopback: L10n.text("手动配置")
            case .off: L10n.text("关闭")
            }
        }
    }

    enum Scheme: String, CaseIterable, Identifiable, Sendable {
        case http, https

        var id: Self { self }
        var title: String { rawValue.uppercased() }
    }

    static let defaultHost = "127.0.0.1"
    static let defaultPort = 9090

    var mode: Mode
    var scheme: Scheme = .http
    var host: String = Self.defaultHost
    var port: Int
    var secret: String

    static let automatic = Self(mode: .automatic, port: defaultPort, secret: "")

    /// Validates a controller host without accepting credentials, paths or query syntax.
    ///
    /// - Parameter raw: Host entered in Settings.
    /// - Returns: A trimmed host suitable for URLComponents, or nil when invalid.
    static func normalizedHost(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 253,
              !trimmed.contains(where: \.isWhitespace),
              trimmed.rangeOfCharacter(from: CharacterSet(charactersIn: "/?#@")) == nil else {
            return nil
        }
        let host = trimmed.hasPrefix("[") && trimmed.hasSuffix("]")
            ? String(trimmed.dropFirst().dropLast()) : trimmed
        guard !host.isEmpty,
              host.filter({ $0 == ":" }).count != 1,
              host.unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-:_%"))
                      .contains($0)
              }) else { return nil }
        return host
    }
}

struct Mihomo {
    private struct Socket: Hashable {
        let local: String
        let port: UInt16
        let peer: String
        let peerPort: UInt16

        static func connected(to pid: Int32) -> Set<Self> {
            let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            let stride = MemoryLayout<proc_fdinfo>.stride
            guard size > 0 else { return [] }
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride)
            let count = fds.withUnsafeMutableBytes {
                proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
            }
            guard count > 0, count < size else { return [] }
            var sockets = Set<Self>()
            for fd in fds.prefix(Int(count) / stride) where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
                var info = socket_fdinfo()
                let length = Int32(MemoryLayout<socket_fdinfo>.size)
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, length) == length,
                      info.psi.soi_kind == SOCKINFO_TCP else { continue }
                var ip = info.psi.soi_proto.pri_tcp.tcpsi_ini
                let ipv4 = ip.insi_vflag & UInt8(INI_IPV4) != 0
                func address(_ buffer: UnsafeRawPointer) -> String? {
                    var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    guard inet_ntop(ipv4 ? AF_INET : AF_INET6, buffer, &text, socklen_t(text.count)) != nil else { return nil }
                    return ApplicationIdentity.processString(text)
                }
                guard ip.insi_fport != 0,
                      let local = ipv4 ? address(&ip.insi_laddr.ina_46.i46a_addr4) : address(&ip.insi_laddr.ina_6),
                      let peer = ipv4 ? address(&ip.insi_faddr.ina_46.i46a_addr4) : address(&ip.insi_faddr.ina_6)
                else { continue }
                sockets.insert(Self(local: local, port: UInt16(bigEndian: UInt16(truncatingIfNeeded: ip.insi_lport)),
                                    peer: peer, peerPort: UInt16(bigEndian: UInt16(truncatingIfNeeded: ip.insi_fport))))
            }
            return sockets
        }
    }

    private struct Connections: Decodable {
        var downloadTotal: UInt64
        var uploadTotal: UInt64
        var connections: [Connection]?
    }

    private struct Connection: Decodable {
        struct Metadata: Decodable {
            var processPath: String?
            var host: String?
            var destinationIP: String?
            var socket: Socket?

            enum CodingKeys: String, CodingKey {
                case processPath, host, destinationIP, network, sourceIP, sourcePort, inboundIP, inboundPort
            }

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                processPath = try fields.decodeIfPresent(String.self, forKey: .processPath)
                host = try fields.decodeIfPresent(String.self, forKey: .host)
                destinationIP = try fields.decodeIfPresent(String.self, forKey: .destinationIP)
                func port(_ key: CodingKeys) -> UInt16? {
                    if let text = try? fields.decode(String.self, forKey: key) { return UInt16(text) }
                    return try? fields.decode(UInt16.self, forKey: key)
                }
                if (try? fields.decode(String.self, forKey: .network)) == "tcp",
                   let local = try? fields.decode(String.self, forKey: .sourceIP),
                   let peer = try? fields.decode(String.self, forKey: .inboundIP),
                   let source = port(.sourcePort), source > 0, let inbound = port(.inboundPort), inbound > 0 {
                    socket = Socket(local: local, port: source, peer: peer, peerPort: inbound)
                }
            }

            var target: String? {
                if let host, !host.isEmpty, host.utf8.count <= 253,
                   host.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_:")).contains($0) }) {
                    return host.lowercased()
                }
                if let destinationIP, !destinationIP.isEmpty,
                   destinationIP.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "0123456789abcdefABCDEF.:").contains($0) }) {
                    return destinationIP
                }
                return nil
            }
        }

        var id: String
        var download: UInt64
        var upload: UInt64
        var start: String?
        var metadata: Metadata?
    }

    private static let loopbackSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0
        ]
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 1.5
        configuration.timeoutIntervalForResource = 2
        return URLSession(configuration: configuration, delegate: RejectHTTPRedirects(), delegateQueue: nil)
    }()

    static func sample(_ config: ProxyConfiguration) async throws -> CounterSnapshot {
        let data: Data
        switch config.mode {
        case .off:
            throw CollectorError.unavailable
        case .automatic:
            data = try await Task.detached(priority: .utility) {
                let socket = "/var/run/clash-verge-service/users/\(getuid())/verge-mihomo.sock"
                var info = stat()
                guard lstat(socket, &info) == 0, info.st_uid == getuid(),
                      info.st_mode & S_IFMT == S_IFSOCK else { throw CollectorError.unavailable }
                return try CommandOutput.read("/usr/bin/curl", arguments: [
                    "--disable", "--noproxy", "*", "--fail", "--silent", "--max-time", "1.5",
                    "--max-filesize", "8000000", "--unix-socket", socket, "http://localhost/connections"
                ])
            }.value
        case .loopback:
            data = try await readLoopback(config)
        }
        return try parse(data)
    }

    static func parse(_ data: Data) throws -> CounterSnapshot {
        let value = try JSONDecoder().decode(Connections.self, from: data)
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let plain = Date.ISO8601FormatStyle()
        let identity = ApplicationIdentity()
        var applications: [String: Application] = [:]
        var counters: [String: Counter] = [:]
        var tools: [String: [Socket: [String]]] = [:]
        for connection in value.connections ?? [] {
            let app: Application
            if let path = connection.metadata?.processPath {
                app = applications[path] ?? identity.resolve(path: path, processName: nil)
                applications[path] = app
            } else {
                app = .unknown
            }
            let start = connection.start.flatMap { (try? fractional.parse($0)) ?? (try? plain.parse($0)) }
            counters[connection.id] = Counter(app: app, bytes: Bytes(down: connection.download, up: connection.upload),
                                              start: start, target: connection.metadata?.target)
            if ProcessAncestry.isTool(app), let path = connection.metadata?.processPath,
               let socket = connection.metadata?.socket, start != nil {
                tools[path, default: [:]][socket, default: []].append(connection.id)
            }
        }
        if !tools.isEmpty { identifyInitiators(tools, counters: &counters) }
        return CounterSnapshot(counters: counters, proxyTotals: Bytes(down: value.downloadTotal, up: value.uploadTotal))
    }

    // Mihomo reports an executable path, not a PID. Match both socket endpoints before walking parents.
    private static func identifyInitiators(_ tools: [String: [Socket: [String]]], counters: inout [String: Counter]) {
        let size = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), nil, 0)
        guard size > 0 else { return }
        var pids = [Int32](repeating: 0, count: Int(size) / MemoryLayout<Int32>.stride + 32)
        let count = pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_UID_ONLY), getuid(), $0.baseAddress, Int32($0.count))
        }
        guard count > 0, Int(count) < pids.count * MemoryLayout<Int32>.stride else { return }
        var matched = Set<String>()
        for pid in pids.prefix(Int(count) / MemoryLayout<Int32>.stride) where pid > 1 {
            guard let path = ApplicationIdentity.executablePath(for: pid), let candidates = tools[path],
                  let start = ProcessTraffic.processStart(pid: pid) else { continue }
            var matches: [String] = []
            for socket in Socket.connected(to: pid) {
                guard let ids = candidates[socket], ids.count == 1, let id = ids.first,
                      let counter = counters[id], let opened = counter.start, start <= opened else { continue }
                matches.append(id)
            }
            guard let first = matches.first, let executor = counters[first]?.app else { continue }
            let owner = ProcessAncestry.initiator(pid: pid, executor: executor, start: start)
            for id in matches {
                counters[id]?.initiator = matched.insert(id).inserted ? owner : nil
            }
        }
    }

    private static func readLoopback(_ config: ProxyConfiguration) async throws -> Data {
        guard let host = ProxyConfiguration.normalizedHost(config.host),
              (1...65535).contains(config.port) else {
            throw CollectorError.unavailable
        }
        var components = URLComponents()
        components.scheme = config.scheme.rawValue
        components.host = host
        components.port = config.port
        components.path = "/connections"
        guard let url = components.url else { throw CollectorError.unavailable }
        var request = URLRequest(url: url)
        if !config.secret.isEmpty {
            request.setValue("Bearer \(config.secret)", forHTTPHeaderField: "Authorization")
        }
        let (bytes, response) = try await loopbackSession.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let response = response as? HTTPURLResponse else { throw CollectorError.invalidResponse }
        if response.statusCode == 401 || response.statusCode == 403 { throw CollectorError.authentication }
        guard response.statusCode == 200, response.expectedContentLength <= 8_000_000 else {
            throw CollectorError.invalidResponse
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 8_000_000 else { throw CollectorError.invalidResponse }
            data.append(byte)
        }
        return data
    }
}
