import Foundation
import Security

enum CredentialStore {
    #if KEYCHAIN_FIXTURE
    static let app = "com.terencedotl.Coronagraph.Test"
    static let service = app + ".vault"
    static let legacy = app + ".legacy"
    #else
    static let app = "com.yoonshi.PulseAtlas"
    static let service = "com.terencedotl.Coronagraph"
    static let legacy = app
    #endif
    static let helper = service + ".Keychain"
    static let proxy = "loopback-controller"
    static let providers: Set<String> = [
        "opencode-go", "deepseek", "openai", "anthropic-api", "google-gemini-api",
        "xai", "openRouter", "mistral", "groq", "together"
    ]

    enum Failure: Error { case unavailable }

    #if KEYCHAIN_HELPER || KEYCHAIN_XPC
    static func requirePeer(_ id: String, on connection: NSXPCConnection) throws {
        guard let pin = Bundle.main.object(forInfoDictionaryKey: "CoronagraphSigner") as? String,
              pin.count == 40, pin.allSatisfy(\.isHexDigit) else { throw Failure.unavailable }
        connection.setCodeSigningRequirement("identifier \"\(id)\" and certificate leaf = H\"\(pin)\"")
    }
    #endif
}

@objc(CoronagraphCredentialAccess)
protocol CredentialAccess {
    func request(_ action: String, account: String, value: Data?, reply: @escaping (Int32, Data?) -> Void)
}

#if !KEYCHAIN_XPC
// One serialized read-modify-write transaction per request, including first-use migration.
final class CredentialVault: NSObject, CredentialAccess, @unchecked Sendable {
    static let shared = CredentialVault()
    private let lock = NSLock()
    private typealias Store = CredentialStore
    private let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Store.service,
        kSecAttrAccount as String: "credentials"
    ]

    private func fetch(_ query: [String: Any]) throws -> Data? {
        var request = query
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw Store.Failure.unavailable }
        return data
    }

    private func legacyQuery(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Store.legacy + (account == Store.proxy ? ".mihomo" : ".ai"),
         kSecAttrAccount as String: account]
    }

    private func save(_ vault: [String: Data], replacing: Bool) throws {
        let data = try JSONEncoder().encode(vault)
        let fields = [kSecValueData as String: data]
        let status = replacing
            ? SecItemUpdate(query as CFDictionary, fields as CFDictionary)
            : SecItemAdd(query.merging(fields) { _, new in new } as CFDictionary, nil)
        guard status == errSecSuccess, try fetch(query) == data else { throw Store.Failure.unavailable }
    }

    private func perform(_ action: String, _ account: String, _ value: Data?) throws -> Data? {
        #if KEYCHAIN_FIXTURE
        if action == "seed" {
            var seed = legacyQuery("opencode-go")
            seed[kSecValueData as String] = Data("test-one".utf8)
            guard SecItemAdd(seed as CFDictionary, nil) == errSecSuccess else { throw Store.Failure.unavailable }
            return nil
        }
        if action == "cleanup" {
            for item in [query, legacyQuery("opencode-go")] {
                guard SecItemDelete(item as CFDictionary) == errSecSuccess else { throw Store.Failure.unavailable }
            }
            return nil
        }
        #endif
        guard Store.providers.contains(account) || account == Store.proxy || (action == "list" && account.isEmpty),
              ["list", "read", "write"].contains(action), (action == "write") == (value != nil),
              (value?.count ?? 0) <= 16384 else { throw Store.Failure.unavailable }
        let data = try fetch(query)
        var vault = try data.map { try JSONDecoder().decode([String: Data].self, from: $0) } ?? [:]
        if action == "list" {
            var names = [String]()
            for name in Store.providers {
                if let stored = vault[name] {
                    if !stored.isEmpty { names.append(name) }
                } else {
                    var request = legacyQuery(name)
                    request[kSecReturnAttributes as String] = true
                    var attributes: CFTypeRef?
                    let status = SecItemCopyMatching(request as CFDictionary, &attributes)
                    guard status == errSecSuccess || status == errSecItemNotFound else { throw Store.Failure.unavailable }
                    if status == errSecSuccess { names.append(name) }
                }
            }
            return try JSONEncoder().encode(names.sorted())
        }
        if let value {
            // Empty entries prevent a removed key from being reimported from a rollback copy.
            vault[account] = value
            try save(vault, replacing: data != nil)
            return nil
        }
        if let key = vault[account] { return key.isEmpty ? nil : key }
        guard let key = try fetch(legacyQuery(account)), !key.isEmpty else { return nil }
        vault[account] = key
        try save(vault, replacing: data != nil)
        return key
    }

    func request(_ action: String, account: String, value: Data?, reply: @escaping (Int32, Data?) -> Void) {
        do {
            let result = try lock.withLock { try perform(action, account, value) }
            reply(0, result)
        } catch {
            reply(1, nil)
        }
    }
}
#endif

#if KEYCHAIN_HELPER
@main
final class KeychainListener: NSObject, NSXPCListenerDelegate {
    static func main() {
        let listener = NSXPCListener.service()
        let delegate = KeychainListener()
        listener.delegate = delegate
        withExtendedLifetime(delegate) { listener.resume() }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        do { try CredentialStore.requirePeer(CredentialStore.app, on: connection) }
        catch { return false }
        connection.exportedInterface = NSXPCInterface(with: CredentialAccess.self)
        connection.exportedObject = CredentialVault.shared
        connection.resume()
        return true
    }
}
#else
struct KeychainSecret: Sendable {
    static let aiService = CredentialStore.service
    static let proxy = Self(service: aiService, account: CredentialStore.proxy)
    let service: String
    let account: String

    func request(_ action: String, value: Data? = nil) throws -> Data? {
        guard service == Self.aiService else { throw CredentialStore.Failure.unavailable }
        #if KEYCHAIN_XPC
        let connection = NSXPCConnection(serviceName: CredentialStore.helper)
        try CredentialStore.requirePeer(CredentialStore.helper, on: connection)
        connection.remoteObjectInterface = NSXPCInterface(with: CredentialAccess.self)
        connection.resume()
        defer { connection.invalidate() }
        guard let client = connection.synchronousRemoteObjectProxyWithErrorHandler({ _ in }) as? CredentialAccess
        else { throw CredentialStore.Failure.unavailable }
        #else
        let client = CredentialVault.shared
        #endif
        var result: Data?
        var success = false
        client.request(action, account: account, value: value) { status, data in
            success = status == 0
            result = data
        }
        guard success else { throw CredentialStore.Failure.unavailable }
        return result
    }

    func read() throws -> String? {
        guard let data = try request("read") else { return nil }
        guard let value = String(data: data, encoding: .utf8) else { throw CredentialStore.Failure.unavailable }
        return value
    }

    func store(_ secret: String) throws {
        _ = try request("write", value: Data(secret.utf8))
    }

    func exists() throws -> Bool {
        guard service == Self.aiService else { return false }
        return try Self.list().contains(account)
    }

    private static func list() throws -> Set<String> {
        let item = Self(service: aiService, account: "")
        guard let data = try item.request("list") else { throw CredentialStore.Failure.unavailable }
        return try JSONDecoder().decode(Set<String>.self, from: data)
    }

    static func accounts(service: String) -> Set<String> {
        guard service == aiService else { return [] }
        return (try? list()) ?? []
    }
}
#endif
