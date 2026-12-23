import Foundation
import Security

@main
enum KeychainFixture {
    static func main() throws {
        let first = KeychainSecret(service: CredentialStore.service, account: "opencode-go")
        let second = KeychainSecret(service: CredentialStore.service, account: "deepseek")
        let other = KeychainSecret(service: CredentialStore.service, account: "unknown")
        switch CommandLine.arguments[1] {
        case "create":
            _ = try first.request("seed")
            let migrated = try first.read()
            precondition(migrated == "test-one")
            try KeychainSecret.proxy.store("test-proxy")
            precondition(KeychainSecret.accounts(service: first.service) == ["opencode-go"])
        case "update":
            let a = try first.read()
            let b = try KeychainSecret.proxy.read()
            precondition(a == "test-one" && b == "test-proxy")
            try second.store("test-two")
            try first.store("updated")
            let changed = try first.read()
            precondition(changed == "updated")
            try second.store("")
            let deleted = try second.read()
            precondition(deleted == nil)
            do {
                _ = try other.read()
                fatalError("Invalid account accepted")
            } catch CredentialStore.Failure.unavailable {}
            try first.store("")
        case "restart":
            let absent = try first.read()
            let kept = try KeychainSecret.proxy.read()
            precondition(absent == nil && kept == "test-proxy")
            _ = try first.request("cleanup")
        case "denied":
            do {
                _ = try first.read()
                fatalError("Untrusted caller accepted")
            } catch CredentialStore.Failure.unavailable {}
        default: fatalError("Unknown operation")
        }
        print("PASS", CommandLine.arguments[1])
    }
}
