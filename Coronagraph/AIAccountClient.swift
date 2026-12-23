import Foundation

final class RejectHTTPRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}

enum AIAccountService: String, CaseIterable, Sendable {
    case openCodeGo = "opencode-go"
    case deepSeek = "deepseek"

    var provider: AIProvider {
        switch self {
        case .openCodeGo: .openCodeGo
        case .deepSeek: .deepSeek
        }
    }

    var name: String { provider.displayName }

    var endpoint: URL {
        switch self {
        case .openCodeGo: URL(string: "https://opencode.ai/inference/go/v1/usage")!
        case .deepSeek: URL(string: "https://api.deepseek.com/user/balance")!
        }
    }

    var credentials: KeychainSecret {
        .init(service: KeychainSecret.aiService, account: rawValue)
    }

    static func validKey(_ key: String) -> Bool {
        !key.isEmpty && key.utf8.count <= 4096 && key.utf8.allSatisfy { (33...126).contains($0) }
    }
}

actor AIAccountClient {
    typealias Issue = AIAgentDiscovery.QuotaState
    static let shared = AIAccountClient()
    private typealias Reply = (data: Data, observed: Date)
    private var requests: [AIAccountService: (started: ContinuousClock.Instant, task: Task<Reply?, Error>)] = [:]
    private let session: URLSession
    private let keyExists: @Sendable (AIAccountService) throws -> Bool
    private let readKey: @Sendable (AIAccountService) throws -> String?
    private var cachedKeys: [AIAccountService: String] = [:]
    private var missingKeys: Set<AIAccountService> = []

    init(session: URLSession = makeSession(),
         readKey: @escaping @Sendable (AIAccountService) throws -> String? = {
             try $0.credentials.read()
         },
         keyExists: @escaping @Sendable (AIAccountService) throws -> Bool = {
             try $0.credentials.exists()
         }) {
        self.session = session
        self.keyExists = keyExists
        self.readKey = readKey
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        return URLSession(configuration: config, delegate: RejectHTTPRedirects(), delegateQueue: nil)
    }

    func hasKey(_ service: AIAccountService) throws -> Bool {
        try keyExists(service)
    }

    func store(_ key: String, for service: AIAccountService) throws {
        guard key.isEmpty || AIAccountService.validKey(key) else { throw Issue.invalidKey }
        try service.credentials.store(key)
        requests.removeValue(forKey: service)?.task.cancel()
        if key.isEmpty {
            cachedKeys.removeValue(forKey: service)
            missingKeys.insert(service)
        } else {
            cachedKeys[service] = key
            missingKeys.remove(service)
        }
    }

    /// Reads each Keychain secret at most once per launch unless it is replaced in the UI.
    private func cachedKey(_ service: AIAccountService) throws -> String? {
        if let key = cachedKeys[service] { return key }
        if missingKeys.contains(service) { return nil }
        guard let key = try readKey(service) else {
            missingKeys.insert(service)
            return nil
        }
        cachedKeys[service] = key
        return key
    }

    func readings() async -> AIAccountReadings {
        async let go = check(.openCodeGo, decode: Self.decodeGo)
        async let balance = check(.deepSeek, decode: Self.decodeBalance)
        return await .init(openCodeGo: go, deepSeek: balance)
    }

    private func check<Value: Sendable>(_ service: AIAccountService,
                                        decode: @Sendable (Data, Date) throws -> Value) async -> Result<Value, Issue>? {
        do {
            guard let reply = try await request(service) else { return nil }
            return .success(try decode(reply.data, reply.observed))
        } catch let issue as Issue {
            return .failure(issue)
        } catch let error as URLError {
            return .failure(error.code == .timedOut ? .timedOut : .unavailable)
        } catch {
            return .failure(.invalidResponse)
        }
    }

    private func request(_ service: AIAccountService) async throws -> Reply? {
        if let prior = requests[service], prior.started.advanced(by: .seconds(60)) > .now {
            return try await prior.task.value
        }
        let key: String
        do {
            guard let value = try cachedKey(service) else { return nil }
            key = value
        } catch { throw Issue.keyUnavailable }
        guard AIAccountService.validKey(key) else { throw Issue.invalidKey }

        let task = Task<Reply?, Error> { [session] in
            var request = URLRequest(url: service.endpoint)
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            try Task.checkCancellation()
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200: break
            case 401: throw Issue.invalidKey
            case 403: throw Issue.accessDenied
            case 429: throw Issue.rateLimited
            default: throw Issue.unavailable
            }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 64 * 1024 else { throw Issue.invalidResponse }
                data.append(byte)
            }
            return (data, .now)
        }
        requests[service] = (.now, task)
        return try await task.value
    }

    static func decodeGo(_ data: Data, observed: Date) throws -> AIUsageSnapshot.Provider {
        struct Meter: Decodable {
            let status: String
            let percent: Int
            let resetsAt: String
        }
        struct Payload: Decodable { let usage: [String: Meter] }
        let usage = try JSONDecoder().decode(Payload.self, from: data).usage
        let intervals: [(String, Int?)] = [("rolling", 300), ("weekly", 10_080), ("monthly", nil)]
        let windows = try intervals.map { id, minutes -> AIUsageSnapshot.Window in
            guard let meter = usage[id], (0...100).contains(meter.percent),
                  meter.status == "ok" || meter.status == "rate-limited",
                  let reset = try? Date.ISO8601FormatStyle().parse(meter.resetsAt) else {
                throw Issue.invalidResponse
            }
            let remaining = meter.status == "rate-limited" ? 0 : Double(100 - meter.percent)
            return .init(id: id, label: id, minutes: minutes, remaining: remaining, resets: reset)
        }
        let provider = AIProvider.openCodeGo
        return .init(id: provider.id, name: provider.displayName, provider: provider, observed: observed,
                     windows: windows, cards: nil, cardExpiry: nil, hasError: false)
    }

    static func decodeBalance(_ data: Data, observed: Date) throws -> DeepSeekBalance {
        struct Entry: Decodable {
            let currency, totalBalance, grantedBalance, toppedUpBalance: String
        }
        struct Payload: Decodable {
            let isAvailable: Bool
            let balanceInfos: [Entry]
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let payload = try decoder.decode(Payload.self, from: data)
        guard !payload.balanceInfos.isEmpty else { throw Issue.invalidResponse }
        var seen = Set<String>()
        let amounts = try payload.balanceInfos.map { entry -> DeepSeekBalance.Amount in
            guard ["CNY", "USD"].contains(entry.currency), seen.insert(entry.currency).inserted,
                  [entry.totalBalance, entry.grantedBalance, entry.toppedUpBalance].allSatisfy({
                      $0.utf8.count <= 36 && $0.wholeMatch(of: /-?[0-9]+(?:\.[0-9]+)?/) != nil
                  }) else { throw Issue.invalidResponse }
            return .init(currency: entry.currency, total: entry.totalBalance,
                         granted: entry.grantedBalance, toppedUp: entry.toppedUpBalance)
        }
        return .init(available: payload.isAvailable, amounts: amounts, observed: observed)
    }
}

/// Describes how an API-key provider is verified through its official API.
struct ProviderAPIKeySpec: Sendable {
    enum Authorization: Sendable {
        case bearer
        case header(name: String)
    }

    enum ResponseKind: Sendable {
        case dataArray
        case modelsArray
        case dataObject
        case flexibleCollection
    }

    let endpoint: URL
    let authorization: Authorization
    var extraHeaders: [String: String] = [:]
    let response: ResponseKind
}

extension SettingsProvider {
    /// Keychain account used to store this provider's API key, if it is an API-key provider.
    var apiKeyAccount: String? {
        switch self {
        case .openAIAPI: "openai"
        case .anthropicAPI, .googleGeminiAPI, .xAI, .openRouter, .mistral, .groq, .together:
            rawValue
        case .codex, .claudeCode, .antigravity, .openCodeGo, .deepSeek: nil
        }
    }

    var apiKeyCredentials: KeychainSecret? {
        apiKeyAccount.map { .init(service: KeychainSecret.aiService, account: $0) }
    }

    /// Official endpoint and response shape used to verify an API key.
    var apiKeySpec: ProviderAPIKeySpec? {
        switch self {
        case .openAIAPI:
            .init(endpoint: URL(string: "https://api.openai.com/v1/models")!, authorization: .bearer,
                  extraHeaders: ["Accept": "application/json"], response: .dataArray)
        case .anthropicAPI:
            .init(endpoint: URL(string: "https://api.anthropic.com/v1/models")!,
                  authorization: .header(name: "x-api-key"),
                  extraHeaders: ["anthropic-version": "2023-06-01", "Accept": "application/json"],
                  response: .dataArray)
        case .googleGeminiAPI:
            .init(endpoint: URL(string: "https://generativelanguage.googleapis.com/v1beta/models")!,
                  authorization: .header(name: "x-goog-api-key"),
                  extraHeaders: ["Accept": "application/json"], response: .modelsArray)
        case .xAI:
            .init(endpoint: URL(string: "https://api.x.ai/v1/models")!, authorization: .bearer,
                  extraHeaders: ["Accept": "application/json"], response: .dataArray)
        case .openRouter:
            .init(endpoint: URL(string: "https://openrouter.ai/api/v1/key")!, authorization: .bearer,
                  extraHeaders: ["Accept": "application/json"], response: .dataObject)
        case .mistral:
            .init(endpoint: URL(string: "https://api.mistral.ai/v1/models")!, authorization: .bearer,
                  extraHeaders: ["Accept": "application/json"], response: .dataArray)
        case .groq:
            .init(endpoint: URL(string: "https://api.groq.com/openai/v1/models")!, authorization: .bearer,
                  extraHeaders: ["Accept": "application/json"], response: .dataArray)
        case .together:
            .init(endpoint: URL(string: "https://api.together.xyz/v1/models")!, authorization: .bearer,
                  extraHeaders: ["Accept": "application/json"], response: .flexibleCollection)
        case .codex, .claudeCode, .antigravity, .openCodeGo, .deepSeek: nil
        }
    }
}

/// Validates API keys for supported providers through their official endpoints.
actor ProviderAPIKeyClient {
    typealias Issue = AIAgentDiscovery.QuotaState
    static let shared = ProviderAPIKeyClient()

    private let session: URLSession
    private let keyExists: @Sendable (SettingsProvider) throws -> Bool
    private let readKey: @Sendable (SettingsProvider) throws -> String?
    private var cachedKeys: [SettingsProvider: String] = [:]
    private var missingKeys: Set<SettingsProvider> = []

    init(session: URLSession = AIAccountClient.makeSession(),
         readKey: @escaping @Sendable (SettingsProvider) throws -> String? = { provider in
             guard let credentials = provider.apiKeyCredentials else { return nil }
             return try credentials.read()
         },
         keyExists: @escaping @Sendable (SettingsProvider) throws -> Bool = { provider in
             guard let credentials = provider.apiKeyCredentials else { return false }
             return try credentials.exists()
         }) {
        self.session = session
        self.keyExists = keyExists
        self.readKey = readKey
    }

    func hasKey(for provider: SettingsProvider) throws -> Bool {
        guard provider.apiKeyCredentials != nil else { return false }
        return try keyExists(provider)
    }

    func store(_ key: String, for provider: SettingsProvider) throws {
        guard let credentials = provider.apiKeyCredentials else { throw Issue.notSupported }
        guard key.isEmpty || AIAccountService.validKey(key) else { throw Issue.invalidKey }
        try credentials.store(key)
        if key.isEmpty {
            cachedKeys.removeValue(forKey: provider)
            missingKeys.insert(provider)
        } else {
            cachedKeys[provider] = key
            missingKeys.remove(provider)
        }
    }

    func validateStoredKey(for provider: SettingsProvider) async -> Result<Date, Issue>? {
        guard provider.apiKeySpec != nil else { return nil }
        let key: String
        do {
            if let cached = cachedKeys[provider] {
                key = cached
            } else if missingKeys.contains(provider) {
                return nil
            } else {
                guard let stored = try readKey(provider) else {
                    missingKeys.insert(provider)
                    return nil
                }
                cachedKeys[provider] = stored
                key = stored
            }
        } catch { return .failure(.keyUnavailable) }
        return await validate(key: key, for: provider)
    }

    func validate(key: String, for provider: SettingsProvider) async -> Result<Date, Issue> {
        guard let spec = provider.apiKeySpec else { return .failure(.notSupported) }
        guard AIAccountService.validKey(key) else { return .failure(.invalidKey) }
        var request = URLRequest(url: spec.endpoint)
        request.httpMethod = "GET"
        switch spec.authorization {
        case .bearer:
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        case .header(let name):
            request.setValue(key, forHTTPHeaderField: name)
        }
        for (field, value) in spec.extraHeaders {
            request.setValue(value, forHTTPHeaderField: field)
        }
        do {
            let (data, response) = try await session.data(for: request)
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200:
                guard Self.validResponse(data, kind: spec.response) else { return .failure(.invalidResponse) }
                return .success(.now)
            case 401: return .failure(.invalidKey)
            case 403: return .failure(.accessDenied)
            case 429: return .failure(.rateLimited)
            default: return .failure(.unavailable)
            }
        } catch let error as URLError {
            return .failure(error.code == .timedOut ? .timedOut : .unavailable)
        } catch {
            return .failure(.invalidResponse)
        }
    }

    private static func validResponse(_ data: Data, kind: ProviderAPIKeySpec.ResponseKind) -> Bool {
        guard data.count <= 4 * 1024 * 1024,
              let object = try? JSONSerialization.jsonObject(with: data) else { return false }
        switch kind {
        case .dataArray:
            guard let dictionary = object as? [String: Any], let array = dictionary["data"] as? [Any] else {
                return false
            }
            return !array.isEmpty
        case .modelsArray:
            guard let dictionary = object as? [String: Any], let array = dictionary["models"] as? [Any] else {
                return false
            }
            return !array.isEmpty
        case .dataObject:
            guard let dictionary = object as? [String: Any], let value = dictionary["data"] as? [String: Any] else {
                return false
            }
            return !value.isEmpty
        case .flexibleCollection:
            if let array = object as? [Any] { return !array.isEmpty }
            if let dictionary = object as? [String: Any], let array = dictionary["data"] as? [Any] {
                return !array.isEmpty
            }
            return false
        }
    }
}

enum ProviderAccountState: Equatable, Sendable {
    case notDetected
    case localRecords
    case signedOut
    case signedIn(account: String?, method: String?)
    case unavailable
}

/// Reads local provider account state through official CLI commands without exposing credentials.
enum ProviderAccountProbe {
    static func load(for provider: SettingsProvider, paths: AIAgentDiscovery.Paths = .current) async -> ProviderAccountState {
        switch provider {
        case .codex: return await codex(paths: paths)
        case .antigravity: return await antigravity(paths: paths)
        case .claudeCode:
            guard let detection = AIAgentDiscovery.detect(in: paths).first(where: { $0.agent == .claude }) else {
                return .notDetected
            }
            return detection.presence == .installed ? .signedIn(account: nil, method: "Claude Code") : .localRecords
        default: return .notDetected
        }
    }

    private static func codex(paths: AIAgentDiscovery.Paths) async -> ProviderAccountState {
        guard let detection = AIAgentDiscovery.detect(in: paths).first(where: { $0.agent == .codex }) else {
            return .notDetected
        }
        guard let executable = detection.executable else { return .localRecords }
        let configHome = detection.codexHome
        do {
            let info = try await Task.detached(priority: .utility) {
                try CodexQuotaClient.readAccount(executable: executable, configHome: configHome)
            }.value
            let type = info.type == "chatgpt" ? "ChatGPT" : info.type
            let method = [type, info.planType].compactMap { $0 }.joined(separator: " · ")
            return .signedIn(account: info.email, method: method.isEmpty ? nil : method)
        } catch CodexQuotaClient.Failure.notSignedIn {
            return .signedOut
        } catch {
            return .unavailable
        }
    }

    private static func antigravity(paths: AIAgentDiscovery.Paths) async -> ProviderAccountState {
        guard let detection = AIAgentDiscovery.detect(in: paths).first(where: { $0.agent == .antigravity }) else {
            return .notDetected
        }
        guard let executable = detection.executable else { return .localRecords }
        guard let command = await run(executable, arguments: ["login", "--status"], timeout: 6) else {
            return .unavailable
        }
        guard command.status == 0 else { return .signedOut }
        let parsed = parseAntigravityStatus(command.output)
        if case .signedOut = parsed { return .signedIn(account: nil, method: nil) }
        return parsed
    }

    /// Parses the single-line output of `agy login --status`.
    static func parseAntigravityStatus(_ output: String) -> ProviderAccountState {
        let prefix = "Signed in as "
        var line = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix(prefix) else { return .signedOut }
        line.removeFirst(prefix.count)
        if line.hasSuffix(".") { line.removeLast() }
        if let open = line.lastIndex(of: "("), line.hasSuffix(")") {
            let name = line[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
            let method = line[line.index(after: open)..<line.index(before: line.endIndex)]
            return .signedIn(account: name.isEmpty ? nil : String(name), method: method.isEmpty ? nil : String(method))
        }
        return .signedIn(account: line.isEmpty ? nil : line, method: nil)
    }

    /// Signs out the CLI account after the UI confirms the action.
    static func logout(_ provider: SettingsProvider, paths: AIAgentDiscovery.Paths = .current) async -> Bool {
        let agent: AIAgentDiscovery.Agent
        switch provider {
        case .codex: agent = .codex
        case .antigravity: agent = .antigravity
        default: return false
        }
        guard let detection = AIAgentDiscovery.detect(in: paths).first(where: { $0.agent == agent }),
              let executable = detection.executable else { return false }
        let codexHome = detection.codexHome
        let overrides = agent == .codex && codexHome != nil ? ["CODEX_HOME": codexHome!.path] : [:]
        return await run(executable, arguments: ["logout"], timeout: 10, overrides: overrides)?.status == 0
    }

    private static func run(_ executable: URL, arguments: [String], timeout: Double,
                            overrides: [String: String] = [:]) async -> (status: Int32, output: String)? {
        let process = Process()
        process.executableURL = executable.resolvingSymlinksInPath()
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        let allowed = Set(["HOME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "XDG_CONFIG_HOME",
                           "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME"])
        var environment = ProcessInfo.processInfo.environment.filter { allowed.contains($0.key) }
        environment["PATH"] = [executable.deletingLastPathComponent().path,
                               "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"].joined(separator: ":")
        environment.merge(overrides) { _, new in new }
        process.environment = environment
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output

        let gate = CommandGate()
        return await withCheckedContinuation { continuation in
            process.terminationHandler = { [output] process in
                let data = output.fileHandleForReading.readDataToEndOfFile()
                guard gate.claim() else { return }
                continuation.resume(returning: (process.terminationStatus, String(decoding: data, as: UTF8.self)))
            }
            do {
                try process.run()
            } catch {
                if gate.claim() { continuation.resume(returning: nil) }
                return
            }
            Task {
                try? await Task.sleep(for: .seconds(timeout))
                guard gate.claim() else { return }
                process.terminate()
                continuation.resume(returning: nil)
            }
        }
    }
}

private final class CommandGate: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return false }
        finished = true
        return true
    }
}
