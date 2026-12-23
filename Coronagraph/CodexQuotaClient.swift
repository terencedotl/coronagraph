import Darwin
import Foundation

extension AIUsageSnapshot {
    /// Only call after the user explicitly selects an installed Codex CLI and opts in to the account lookup.
    /// The CLI handles its existing authentication; Coronagraph neither reads tokens nor starts a model turn.
    static func readCodexCLI(at executable: URL) throws -> Self {
        try CodexQuotaClient.read(executable: executable)
    }
}

enum CodexQuotaClient {
    struct AccountInfo: Equatable, Sendable {
        let type: String
        let email: String?
        let planType: String?
    }

    enum Failure: LocalizedError {
        case executable, timeout, connection, unexpected, accountUnavailable, version, notSignedIn, accountUnsupported
        var errorDescription: String? {
            switch self {
            case .executable: NSLocalizedString("所选 Codex CLI 不可执行。", comment: "")
            case .timeout: NSLocalizedString("读取 Codex 账号额度超时。", comment: "")
            case .connection: NSLocalizedString("无法连接所选的 Codex CLI。", comment: "")
            case .unexpected: NSLocalizedString("Codex CLI 返回了无法识别的额度数据。", comment: "")
            case .accountUnavailable: NSLocalizedString("Codex 未返回账号额度；请确认 CLI 已登录 ChatGPT 且能联网。", comment: "")
            case .version: NSLocalizedString("所选 Codex CLI 版本不支持读取账号额度。", comment: "")
            case .notSignedIn: NSLocalizedString("Codex CLI 尚未登录。", comment: "")
            case .accountUnsupported: NSLocalizedString("Codex CLI 当前登录方式未提供 ChatGPT 订阅额度。", comment: "")
            }
        }
    }

    // https://learn.chatgpt.com/docs/app-server#6-rate-limits-chatgpt
    // The wire schema is also generated locally by Codex CLI 0.178.0 without an account.
    static func read(executable: URL, timeout: Double = 15, checkSignIn: Bool = false, configHome: URL? = nil) throws -> AIUsageSnapshot {
        guard executable.isFileURL, executable.lastPathComponent == "codex" else { throw Failure.executable }
        let resolved = executable.resolvingSymlinksInPath()
        guard (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isExecutableFile(atPath: resolved.path) else { throw Failure.executable }

        let process = Process()
        process.executableURL = resolved
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        let allowed = Set(["LANG", "LC_ALL", "LC_CTYPE", "TMPDIR"])
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        var environment = ProcessInfo.processInfo.environment.filter { allowed.contains($0.key) }
        environment["HOME"] = home.path
        if let configured = configHome?.resolvingSymlinksInPath().standardizedFileURL,
           configured.path.hasPrefix(home.path + "/") {
            environment["CODEX_HOME"] = configured.path
        }
        environment["PATH"] = [executable.deletingLastPathComponent().path,
                               "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"].joined(separator: ":")
        process.environment = environment

        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting, reader = output.fileHandleForReading
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw Failure.connection }
        do { try process.run() } catch { throw Failure.connection }
        defer {
            try? writer.close()
            try? reader.close()
            if process.isRunning { process.terminate() }
        }

        let limit = UInt64(min(max(timeout, 0.05), 45) * 1_000_000_000)
        let deadline = DispatchTime.now().uptimeNanoseconds + limit
        var pipe = ResponsePipe(fileDescriptor: reader.fileDescriptor, deadline: deadline)
        func send(_ line: String) throws {
            do { try writer.write(contentsOf: Data((line + "\n").utf8)) }
            catch { throw Failure.connection }
        }
        try send(#"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"coronagraph","title":"Coronagraph","version":"1.0"},"capabilities":{"explicitGatewayOauth":true}}}"#)
        _ = try pipe.reply(id: 1)
        try send(#"{"method":"initialized","params":{}}"#)
        if checkSignIn {
            // The official server inspects its own auth. Do not refresh a token, sign in, or decode account identity.
            try send(#"{"id":3,"method":"account/read","params":{"refreshToken":false}}"#)
            let response = try pipe.reply(id: 3)
            guard let result = try? JSONDecoder().decode(AuthReply.self, from: response).result else {
                throw Failure.unexpected
            }
            guard let account = result.account else { throw Failure.notSignedIn }
            guard ["chatgpt", "chatgptAuthTokens"].contains(account.type) else { throw Failure.accountUnsupported }
        }
        try send(#"{"id":2,"method":"account/rateLimits/read"}"#)
        return try decodeReply(pipe.reply(id: 2), observed: .now)
    }

    /// Reads the signed-in Codex account summary without reading credentials.
    ///
    /// - Parameters:
    ///   - executable: Official `codex` executable discovered on this Mac.
    ///   - timeout: Maximum number of seconds to wait for the app-server reply.
    ///   - configHome: Optional local `CODEX_HOME` inside the current user's home.
    /// - Returns: Non-secret account metadata reported by the official app-server.
    static func readAccount(executable: URL, timeout: Double = 8, configHome: URL? = nil) throws -> AccountInfo {
        guard executable.isFileURL, executable.lastPathComponent == "codex" else { throw Failure.executable }
        let resolved = executable.resolvingSymlinksInPath()
        guard (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isExecutableFile(atPath: resolved.path) else { throw Failure.executable }

        let process = Process()
        process.executableURL = resolved
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        let allowed = Set(["LANG", "LC_ALL", "LC_CTYPE", "TMPDIR"])
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        var environment = ProcessInfo.processInfo.environment.filter { allowed.contains($0.key) }
        environment["HOME"] = home.path
        if let configured = configHome?.resolvingSymlinksInPath().standardizedFileURL,
           configured.path.hasPrefix(home.path + "/") {
            environment["CODEX_HOME"] = configured.path
        }
        environment["PATH"] = [executable.deletingLastPathComponent().path,
                               "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"].joined(separator: ":")
        process.environment = environment

        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting, reader = output.fileHandleForReading
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw Failure.connection }
        do { try process.run() } catch { throw Failure.connection }
        defer {
            try? writer.close()
            try? reader.close()
            if process.isRunning { process.terminate() }
        }

        let limit = UInt64(min(max(timeout, 0.05), 45) * 1_000_000_000)
        let deadline = DispatchTime.now().uptimeNanoseconds + limit
        var pipe = ResponsePipe(fileDescriptor: reader.fileDescriptor, deadline: deadline)
        func send(_ line: String) throws {
            do { try writer.write(contentsOf: Data((line + "\n").utf8)) }
            catch { throw Failure.connection }
        }
        try send(#"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"coronagraph","title":"Coronagraph","version":"1.0"},"capabilities":{"explicitGatewayOauth":true}}}"#)
        _ = try pipe.reply(id: 1)
        try send(#"{"method":"initialized","params":{}}"#)
        try send(#"{"id":3,"method":"account/read","params":{"refreshToken":false}}"#)
        let response = try pipe.reply(id: 3)
        return try decodeAccountReply(response)
    }

    /// Decodes the non-secret account fields returned by `account/read`.
    ///
    /// - Parameter data: JSON-RPC reply line from the official Codex app-server.
    /// - Returns: Account email, plan and authentication type when signed in.
    static func decodeAccountReply(_ data: Data) throws -> AccountInfo {
        guard let result = try? JSONDecoder().decode(AuthReply.self, from: data).result else {
            throw Failure.unexpected
        }
        guard let account = result.account else { throw Failure.notSignedIn }
        return AccountInfo(type: account.type, email: account.email, planType: account.planType)
    }

    private struct AuthReply: Decodable {
        let result: State
        struct State: Decodable { let account: Account? }
        struct Account: Decodable {
            let type: String
            let email: String?
            let planType: String?
        }
    }

    private struct Header: Decodable {
        let id: Int?
        let method: String?
        let error: RPCError?
        struct RPCError: Decodable { let code: Int }
    }

    private struct Reply: Decodable {
        let id: Int
        let result: Result
        struct Result: Decodable {
            let rateLimits: Limits
            let rateLimitsByLimitId: [String: Limits]?
            let rateLimitResetCredits: ResetCredits?
        }
        struct Limits: Decodable {
            let limitId: String?
            let limitName: String?
            let primary: Bucket?
            let secondary: Bucket?
        }
        struct Bucket: Decodable {
            let usedPercent: Double?
            let windowDurationMins: Int?
            let resetsAt: Double?
        }
        struct ResetCredits: Decodable {
            let availableCount: Int
            let credits: [Credit]?
        }
        struct Credit: Decodable {
            let status: String?
            let expiresAt: Double?
        }
    }

    static func decodeReply(_ data: Data, observed: Date) throws -> AIUsageSnapshot {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data), reply.id == 2 else {
            throw Failure.unexpected
        }
        let result = reply.result
        let buckets = result.rateLimitsByLimitId.flatMap { $0.isEmpty ? nil : $0 } ??
            [NativeAIUsage.label(result.rateLimits.limitId) ?? "codex": result.rateLimits]
        let ids = buckets.keys.filter { NativeAIUsage.label($0) != nil }.sorted {
            if $0 == "codex" || $1 == "codex" { return $0 == "codex" && $1 != "codex" }
            return $0 < $1
        }
        guard !ids.isEmpty else { throw Failure.unexpected }
        let count = result.rateLimitResetCredits.flatMap { $0.availableCount >= 0 ? $0.availableCount : nil }
        let expiry = (count ?? 0) > 0 ? result.rateLimitResetCredits?.credits?.compactMap { credit in
            guard credit.status == "available", let date = NativeAIUsage.epoch(credit.expiresAt),
                  date > observed else { return nil as Date? }
            return date
        }.min() : nil
        return .init(providers: ids.compactMap { id in
            guard let bucket = buckets[id] else { return nil }
            let windows = [("primary", bucket.primary), ("secondary", bucket.secondary)].compactMap { key, field in
                field.flatMap { NativeAIUsage.window(key, $0.windowDurationMins, $0.usedPercent, NativeAIUsage.epoch($0.resetsAt)) }
            }
            let label = id == "codex" ? "Codex" : "Codex · " + (NativeAIUsage.label(bucket.limitName) ?? id)
            return .init(id: id, name: label, provider: .openAI, observed: observed, windows: windows, cards: count,
                         cardExpiry: expiry, hasError: false)
        })
    }

    private struct ResponsePipe {
        let fileDescriptor: Int32
        let deadline: UInt64
        private var buffer = Data()
        private var bytesRead = 0

        init(fileDescriptor: Int32, deadline: UInt64) {
            self.fileDescriptor = fileDescriptor
            self.deadline = deadline
        }

        mutating func reply(id: Int) throws -> Data {
            let decoder = JSONDecoder()
            while true {
                if let newline = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[..<newline])
                    buffer.removeSubrange(...newline)
                    guard let header = try? decoder.decode(Header.self, from: line),
                          header.id == id, header.method == nil else { continue }
                    if let error = header.error {
                        throw error.code == -32601 ? Failure.version : Failure.accountUnavailable
                    }
                    return line
                }
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < deadline else { throw Failure.timeout }
                var pfd = pollfd(fd: fileDescriptor, events: Int16(POLLIN), revents: 0)
                let wait = Int32(max(1, (deadline - now) / 1_000_000))
                let result = Darwin.poll(&pfd, 1, wait)
                if result == -1 && errno == EINTR { continue }
                guard result >= 0 else { throw Failure.connection }
                if result == 0 { throw Failure.timeout }

                var chunk = [UInt8](repeating: 0, count: 8192)
                let length = chunk.withUnsafeMutableBytes { Darwin.read(fileDescriptor, $0.baseAddress, $0.count) }
                if length == -1 && errno == EINTR { continue }
                guard length > 0 else { throw Failure.connection }
                bytesRead += length
                guard bytesRead <= 1024 * 1024 else { throw Failure.unexpected }
                buffer.append(contentsOf: chunk.prefix(length))
            }
        }
    }
}
