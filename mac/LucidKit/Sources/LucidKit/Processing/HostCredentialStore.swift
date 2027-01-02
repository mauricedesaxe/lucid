import Foundation
import Security

struct HostCredential: Codable {
    let origin: String
    let token: String
    let automatic: Bool
}

protocol HostCredentialStore: Sendable {
    func read() async throws -> Data?
    func save(_ credential: Data) async throws
    func remove() async throws
}

// Security may wait for the user to trust a new ad-hoc build. Never block the app's main actor.
actor LoginKeychain: HostCredentialStore {
    #if DEBUG
        private let service = "Lucid.RouteB.Debug"
    #else
        private let service = "Lucid.RouteB"
    #endif

    // Keep the address with the secret, never in editable preferences. The flag only allows
    // resumption and can be turned off even if a locked Keychain refuses deletion.
    private var resumeKey: String { service + ".resume" }

    private var item: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "subscription-host",
        ]
    }

    func read() throws -> Data? {
        guard let resume = UserDefaults.standard.object(forKey: resumeKey) as? Bool else { return nil }
        guard resume else {
            try remove()
            return nil
        }
        var query = item
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        try Self.check(status)
        guard let data = value as? Data else { throw HostFailure.storage }
        return data
    }

    func save(_ credential: Data) throws {
        var query = item
        let attributes = [kSecValueData as String: credential]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            query[kSecValueData as String] = credential
            status = SecItemAdd(query as CFDictionary, nil)
        }
        try Self.check(status)
        UserDefaults.standard.set(true, forKey: resumeKey)
    }

    func remove() throws {
        UserDefaults.standard.set(false, forKey: resumeKey)
        let status = SecItemDelete(item as CFDictionary)
        if status != errSecItemNotFound { try Self.check(status) }
        UserDefaults.standard.removeObject(forKey: resumeKey)
    }

    static func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecAuthFailed, errSecUserCanceled: throw HostFailure.accessDenied
        case errSecDatabaseLocked, errSecInteractionNotAllowed, errSecInteractionRequired: throw HostFailure.locked
        default: throw HostFailure.storage
        }
    }
}
