import Foundation
import Security

// MARK: - LoungeIdentityStore
//
// Persists the YouTube Lounge TV screen identity (`screenId`, `deviceId`,
// `screenName`, `loungeToken`, `tokenExpiresAt`) so paired remotes remain
// linked across app launches.
//
// In production (`LoungeIdentityStore.shared`), the secret `loungeToken` is
// stored in the Keychain while non-secret metadata (`screenId`, `deviceId`,
// `screenName`, `tokenExpiresAt`) lives in UserDefaults. Unit tests created
// via `init(suiteName:)` keep everything isolated in that UserDefaults suite
// so tests never touch the host Keychain.

public actor LoungeIdentityStore {
    public static let shared = LoungeIdentityStore()

    static let defaultsKey = "st_lounge_screen_identity"
    private static let keychainService = "com.smarttube.lounge"
    private static let keychainTokenKey = "st_lounge_token"

    private let defaults: UserDefaults
    private let useKeychain: Bool
    private var cached: LoungeScreenIdentity?

    private init() {
        self.defaults = .standard
        self.useKeychain = true
        self.cached = Self.read(from: .standard, useKeychain: true)
    }

    /// Designated initializer for unit tests using an isolated UserDefaults suite.
    public init(suiteName: String) {
        let store = UserDefaults(suiteName: suiteName) ?? .standard
        self.defaults = store
        self.useKeychain = false
        self.cached = Self.read(from: store, useKeychain: false)
    }

    public func load() -> LoungeScreenIdentity? {
        cached
    }

    public func save(_ identity: LoungeScreenIdentity) {
        cached = identity
        var persisted = identity
        if useKeychain {
            Self.kcSet(service: Self.keychainService, key: Self.keychainTokenKey, value: identity.loungeToken)
            persisted.loungeToken = nil
        }
        guard let data = try? JSONEncoder().encode(persisted) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    public func clear() {
        cached = nil
        defaults.removeObject(forKey: Self.defaultsKey)
        if useKeychain {
            Self.kcDelete(service: Self.keychainService, key: Self.keychainTokenKey)
        }
    }

    private static func read(from defaults: UserDefaults, useKeychain: Bool) -> LoungeScreenIdentity? {
        guard let data = defaults.data(forKey: defaultsKey),
            var identity = try? JSONDecoder().decode(LoungeScreenIdentity.self, from: data)
        else { return nil }
        if useKeychain {
            if let kcToken = kcGet(service: keychainService, key: keychainTokenKey) {
                identity.loungeToken = kcToken
            } else if let legacyToken = identity.loungeToken, !legacyToken.isEmpty {
                // Migrate legacy UserDefaults token into Keychain and scrub UserDefaults copy.
                kcSet(service: keychainService, key: keychainTokenKey, value: legacyToken)
                var scrubbed = identity
                scrubbed.loungeToken = nil
                if let scrubbedData = try? JSONEncoder().encode(scrubbed) {
                    defaults.set(scrubbedData, forKey: defaultsKey)
                }
            }
        }
        return identity
    }

    // MARK: - Keychain Helpers

    private static func kcGet(service: String, key: String) -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: key,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
            let data = result as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func kcSet(service: String, key: String, value: String?) {
        let deleteQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: key,
        ]
        SecItemDelete(deleteQuery as CFDictionary)
        guard let value, let data = value.data(using: .utf8) else { return }
        let addQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: key,
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
        ]
        SecItemAdd(addQuery as CFDictionary, nil)
    }

    private static func kcDelete(service: String, key: String) {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: key,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
