import Foundation

struct PairingConfiguration: Codable, Equatable {
    let record: Data
    let port: UInt16

    init(base64Record: String, port: UInt16) throws {
        let encoded = base64Record.filter { !$0.isWhitespace }
        guard let record = Data(base64Encoded: encoded) else {
            throw PairingConfigurationError.invalidRecord
        }
        try self.init(record: record, port: port)
    }

    init(record: Data, port: UInt16) throws {
        guard port > 0 else { throw PairingConfigurationError.invalidPort }

        struct RemotePairingRecord: Decodable {
            let identifier: String
            let publicKey: Data
            let privateKey: Data

            enum CodingKeys: String, CodingKey {
                case identifier
                case publicKey = "public_key"
                case privateKey = "private_key"
            }
        }

        guard let decoded = try? PropertyListDecoder().decode(RemotePairingRecord.self, from: record),
              !decoded.identifier.isEmpty, decoded.publicKey.count == 32, decoded.privateKey.count == 32
        else { throw PairingConfigurationError.invalidRecord }

        self.record = record
        self.port = port
    }
}

enum PairingConfigurationError: LocalizedError {
    case invalidPort
    case invalidRecord

    var errorDescription: String? {
        switch self {
        case .invalidPort:
            return NSLocalizedString("Enter a pairing port between 1 and 65535.", comment: "Invalid pairing port")
        case .invalidRecord:
            return NSLocalizedString("Enter a valid Apple TV RemotePairing record in Base64.", comment: "Invalid pairing record")
        }
    }
}
