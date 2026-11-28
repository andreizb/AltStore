import Foundation
import Security

enum PairingKeychain {
    static func load() throws -> PairingConfiguration? {
        let configuration = try DeviceKeychain.load(PairingConfiguration.self, account: .pairing)
        return try configuration.map { try PairingConfiguration(record: $0.record, port: $0.port) }
    }

    static func save(_ configuration: PairingConfiguration) throws {
        try DeviceKeychain.save(configuration, account: .pairing)
    }

    static func delete() throws {
        try DeviceKeychain.delete(.pairing)
    }
}

enum DeviceKeychain {
    enum Account: String {
        case pairing = "device-pairing"
        case signing = "signing-identity"
    }

    private static func query(for account: Account) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "io.altstore.tvos",
            kSecAttrAccount as String: account.rawValue
        ]
    }

    static func load<Value: Decodable>(_ type: Value.Type, account: Account) throws -> Value? {
        var request = query(for: account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        guard status != errSecItemNotFound else { return nil }
        try check(status)
        guard let data = result as? Data else {
            throw CocoaError(.coderReadCorrupt)
        }
        return try PropertyListDecoder().decode(type, from: data)
    }

    static func save<Value: Encodable>(_ value: Value, account: Account) throws {
        let data = try PropertyListEncoder().encode(value)
        let query = query(for: account)
        let dataAttribute = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, dataAttribute as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            item[kSecValueData as String] = data
            try check(SecItemAdd(item as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    static func delete(_ account: Account) throws {
        let status = SecItemDelete(query(for: account) as CFDictionary)
        if status != errSecItemNotFound {
            try check(status)
        }
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}
