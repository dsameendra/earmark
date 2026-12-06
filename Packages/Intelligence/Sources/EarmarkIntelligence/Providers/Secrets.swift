import AppCore
import Foundation
import Security

/// An API key. It prints as "<redacted>", so it cannot reach a log or an error message by accident.
public struct Secret: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let value: String

    /// nil for an empty key or one with spaces, line breaks or other characters that do not belong in a header.
    public init?(_ raw: String) {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F }) else { return nil }
        value = key
    }

    /// Only for the request header and the Keychain.
    func reveal() -> String { value }
    /// The last four characters, for Settings; nothing for a very short string.
    public var hint: String { value.count > 8 ? String(value.suffix(4)) : "" }
    public var description: String { "<redacted>" }
    public var debugDescription: String { "<redacted>" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

public enum SecretStoreError: Error, Sendable, Equatable {
    case unreadable(Int32)
    case unwritable(Int32)
}

public protocol SecretStore: Sendable {
    func key(for provider: AIProviderID) throws -> Secret?
    func set(_ key: Secret, for provider: AIProviderID) throws
    func remove(for provider: AIProviderID) throws
}

/// Generic passwords in the login Keychain (the data-protection Keychain needs an entitlement a self-signed app cannot have),
/// one account per provider. Tests never create this: they use a store in memory.
public struct KeychainSecretStore: SecretStore {
    private let service: String

    /// `service` is "<bundle id>.ai".
    public init(service: String) { self.service = service }

    private func query(_ provider: AIProviderID) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: provider.rawValue]
    }

    public func key(for provider: AIProviderID) throws -> Secret? {
        var query = query(provider)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let key = Secret(String(decoding: data, as: UTF8.self)) else {
            throw SecretStoreError.unreadable(status)
        }
        return key
    }

    public func set(_ key: Secret, for provider: AIProviderID) throws {
        let data = Data(key.reveal().utf8)
        var status = SecItemUpdate(query(provider) as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(provider)
            item[kSecValueData] = data
            item[kSecAttrLabel] = "Earmark AI key"
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SecretStoreError.unwritable(status) }
    }

    public func remove(for provider: AIProviderID) throws {
        let status = SecItemDelete(query(provider) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SecretStoreError.unwritable(status) }
    }
}
