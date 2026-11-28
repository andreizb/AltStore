import Foundation

enum SetupAppData {
    static func file(named name: String) throws -> URL {
        let fileManager = FileManager.default
        let cache = try fileManager.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        let file = cache.appendingPathComponent(name)
        if fileManager.fileExists(atPath: file.path) { return file }

        // Earlier builds imported signing credentials from Documents.
        if let documents = try? fileManager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false) {
            let previousFile = documents.appendingPathComponent(name)
            if fileManager.fileExists(atPath: previousFile.path) { return previousFile }
        }
        return file
    }
}

struct PairingConfiguration: Codable, Equatable {
    let record: Data
    let port: UInt16

    private enum CodingKeys: String, CodingKey {
        case record, port
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(record: values.decode(Data.self, forKey: .record), port: values.decode(UInt16.self, forKey: .port))
    }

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
            return NSLocalizedString("Provide a valid Apple TV RemotePairing record.", comment: "Invalid pairing record")
        }
    }
}
