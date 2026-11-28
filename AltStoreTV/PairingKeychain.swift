import Foundation
import Security

enum PairingKeychain {
    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "io.altstore.tvos",
            kSecAttrAccount as String: "device-pairing"
        ]
    }

    static func load() throws -> PairingConfiguration? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        guard status != errSecItemNotFound else { return nil }
        try check(status)
        guard let data = result as? Data else { throw PairingConfigurationError.invalidRecord }
        let configuration = try PropertyListDecoder().decode(PairingConfiguration.self, from: data)
        return try PairingConfiguration(record: configuration.record, port: configuration.port)
    }

    static func save(_ configuration: PairingConfiguration) throws {
        let data = try PropertyListEncoder().encode(configuration)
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

    static func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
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
