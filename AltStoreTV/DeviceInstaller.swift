import Foundation
import IDevice

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Transfers an already signed app to this Apple TV using its existing pairing record.
struct DeviceInstaller: Sendable {
    #if os(tvOS)
    private static let host = "10.7.0.1" // Default LocalDevVPN peer address.
    private static let queue = DispatchQueue(label: "io.altstore.tvos.install")

    let pairingRecord: Data
    let pairingPort: UInt16

    func installSignedIPA(at fileURL: URL) async throws {
        try await withPairingPort { port in
            try install(fileURL, port: port)
        }
    }

    func removeApp(bundleIdentifier: String) async throws {
        try await withPairingPort { port in
            try withDevice(port: port) { adapter, handshake in
                try Self.withInstallationProxy(adapter, handshake) { client in
                    try Self.check(installation_proxy_uninstall(client, bundleIdentifier, nil))
                }
            }
        }
    }

    func installedApps(matching identifiers: Set<String>) async throws -> Set<String> {
        guard !identifiers.isEmpty else { return [] }
        return try await withPairingPort { port in
            try withDevice(port: port) { adapter, handshake in
                try Self.withInstallationProxy(adapter, handshake) { client in
                    let options = plist_new_dict()
                    defer { plist_free(options) }
                    let attributes = plist_new_array()
                    plist_array_append_item(attributes, plist_new_string("CFBundleIdentifier"))
                    plist_dict_set_item(options, "ReturnAttributes", attributes)
                    plist_dict_set_item(options, "ApplicationType", plist_new_string("User"))

                    var result: UnsafeMutablePointer<plist_t?>?
                    var count = 0
                    try Self.check(installation_proxy_browse(client, options, &result, &count))
                    defer { idevice_plist_array_free(result, UInt(count)) }
                    guard count > 0 else { return [] }
                    guard let result else { throw DeviceInstallError.invalidAppList }

                    var found = Set<String>()
                    for index in 0..<count {
                        guard let app = result[index], plist_get_node_type(app) == PLIST_DICT,
                              let identifier = plist_dict_get_item(app, "CFBundleIdentifier") else {
                            throw DeviceInstallError.invalidAppList
                        }
                        var length: UInt64 = 0
                        guard let bytes = plist_get_string_ptr(identifier, &length), let size = Int(exactly: length),
                              let name = String(bytes: UnsafeRawBufferPointer(start: bytes, count: size), encoding: .utf8),
                              !name.isEmpty else {
                            throw DeviceInstallError.invalidAppList
                        }
                        let key = name.lowercased()
                        if identifiers.contains(key) { found.insert(key) }
                    }
                    return found
                }
            }
        }
    }

    func verifyPairing() async throws -> UInt16 {
        try await withPairingPort { port in
            try withDevice(port: port) { _, handshake in
                for service in InstallationService.allCases {
                    var available = false
                    try Self.check(rsd_service_available(handshake, service.rawValue, &available))
                    guard available else { throw DeviceInstallError.missingService(service) }
                }
            }
            return port
        }
    }

    private func withPairingPort<Value: Sendable>(
        _ operation: @escaping @Sendable (UInt16) throws -> Value
    ) async throws -> Value {
        do {
            return try await perform { try operation(pairingPort) }
        } catch let error as DeviceInstallError {
            guard case .connectionFailed = error,
                  let port = await PairingPortDiscovery.localPort(excluding: pairingPort) else { throw error }
            return try await perform { try operation(port) }
        }
    }

    private func perform<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            Self.queue.async {
                continuation.resume(with: Result(catching: operation))
            }
        }
    }

    private func install(_ fileURL: URL, port: UInt16) throws {
        try withDevice(port: port) { adapter, handshake in
            try Self.installSignedIPA(at: fileURL, adapter: adapter, handshake: handshake)
        }
    }

    private func withDevice<Value>(port: UInt16, _ operation: (OpaquePointer, OpaquePointer) throws -> Value) throws -> Value {
        guard !pairingRecord.isEmpty, port != 0 else {
            throw DeviceInstallError.invalidPairing
        }

        var pairing: OpaquePointer?
        try pairingRecord.withUnsafeBytes { data in
            let bytes = data.bindMemory(to: UInt8.self)
            try Self.check(rp_pairing_file_from_bytes(bytes.baseAddress, UInt(bytes.count), &pairing))
        }
        guard let pairing else { throw DeviceInstallError.invalidPairing }
        defer { rp_pairing_file_free(pairing) }

        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        inet_pton(AF_INET, Self.host, &address.sin_addr)

        var adapter: OpaquePointer?
        var handshake: OpaquePointer?
        defer {
            if let handshake { rsd_handshake_free(handshake) }
            if let adapter { adapter_free(adapter) }
        }
        let connectionError = withUnsafePointer(to: &address) { address in
            address.withMemoryRebound(to: idevice_sockaddr.self, capacity: 1) { endpoint in
                // The tvOS build only verifies the stored record. A revoked record fails here.
                tunnel_create_rppairing(
                    endpoint, idevice_socklen_t(MemoryLayout<sockaddr_in>.size), "AltStore",
                    pairing, nil, nil, &adapter, &handshake
                )
            }
        }
        if let error = connectionError {
            defer { idevice_error_free(error) }
            throw DeviceInstallError.connectionFailed(error.pointee.code, error.pointee.sub_code)
        }
        guard let adapter, let handshake else { throw DeviceInstallError.unavailable }
        return try operation(adapter, handshake)
    }

    #endif

    static func installSignedIPA(at fileURL: URL, adapter: OpaquePointer, handshake: OpaquePointer) throws {
        guard fileURL.isFileURL, fileURL.pathExtension.lowercased() == "ipa" else {
            throw DeviceInstallError.invalidPackage
        }
        let input = try FileHandle(forReadingFrom: fileURL)
        defer { try? input.close() }
        guard let firstChunk = try input.read(upToCount: 256 * 1024), !firstChunk.isEmpty else {
            throw DeviceInstallError.invalidPackage
        }

        try install(from: input, firstChunk: firstChunk, adapter: adapter, handshake: handshake)
    }

    private static func install(from input: FileHandle, firstChunk: Data, adapter: OpaquePointer, handshake: OpaquePointer) throws {
        var transferClient: OpaquePointer?
        defer { if let transferClient { afc_client_free(transferClient) } }
        try Self.check(afc_client_connect_rsd(adapter, handshake, &transferClient))
        guard let transferClient else { throw DeviceInstallError.unavailable }

        let stagingPath = "/PublicStaging/AltStore-\(UUID().uuidString).ipa"
        var stagedFile: OpaquePointer?
        defer {
            if let stagedFile, let error = afc_file_close(stagedFile) { idevice_error_free(error) }
            if let error = afc_remove_path(transferClient, stagingPath) { idevice_error_free(error) }
        }
        try Self.check(afc_file_open(transferClient, stagingPath, AfcWrOnly, &stagedFile))
        guard let file = stagedFile else { throw DeviceInstallError.unavailable }

        var chunk = firstChunk
        repeat {
            try chunk.withUnsafeBytes { data in
                let bytes = data.bindMemory(to: UInt8.self)
                try Self.check(afc_file_write(file, bytes.baseAddress, bytes.count))
            }
            chunk = try input.read(upToCount: 256 * 1024) ?? Data()
        } while !chunk.isEmpty

        stagedFile = nil // The close function consumes the handle, including on failure.
        try Self.check(afc_file_close(file))

        try Self.withInstallationProxy(adapter, handshake) { client in
            try Self.check(installation_proxy_install(client, stagingPath, nil))
        }
    }

    private static func withInstallationProxy<Value>(
        _ adapter: OpaquePointer, _ handshake: OpaquePointer, _ operation: (OpaquePointer) throws -> Value
    ) throws -> Value {
        var client: OpaquePointer?
        defer { if let client { installation_proxy_client_free(client) } }
        try Self.check(installation_proxy_connect_rsd(adapter, handshake, &client))
        guard let client else { throw DeviceInstallError.unavailable }
        return try operation(client)
    }

    private static func check(_ error: UnsafeMutablePointer<IdeviceFfiError>?) throws {
        guard let error else { return }
        defer { idevice_error_free(error) }
        throw DeviceInstallError.serviceFailed(error.pointee.code, error.pointee.sub_code)
    }
}

enum InstallationService: String, CaseIterable {
    case fileTransfer = "com.apple.afc.shim.remote"
    case installation = "com.apple.mobile.installation_proxy.shim.remote"
}

enum DeviceInstallError: LocalizedError {
    case invalidPackage
    case invalidPairing
    case unavailable
    case invalidAppList
    case missingService(InstallationService)
    case connectionFailed(Int32, Int32)
    case serviceFailed(Int32, Int32)

    var errorDescription: String? {
        switch self {
        case .invalidPackage:
            return NSLocalizedString("The signed IPA is missing or empty.", comment: "Install package error")
        case .invalidPairing:
            return NSLocalizedString("Set up Apple TV pairing before installing apps.", comment: "Missing TV pairing")
        case .unavailable:
            return NSLocalizedString("The Apple TV installation service is unavailable.", comment: "Device service error")
        case .invalidAppList:
            return NSLocalizedString("Apple TV returned an incomplete list of installed apps.", comment: "Installed app check error")
        case .missingService(.fileTransfer):
            return NSLocalizedString("Pairing connected, but this Apple TV did not advertise its file transfer service.", comment: "Pairing setup check")
        case .missingService(.installation):
            return NSLocalizedString("Pairing connected, but this Apple TV did not advertise its app installation service.", comment: "Pairing setup check")
        case .connectionFailed(let code, let subcode):
            let format = NSLocalizedString("Could not connect to the paired Apple TV (%d, %d).", comment: "Device connection error")
            return String(format: format, code, subcode)
        case .serviceFailed(let code, let subcode):
            let format = NSLocalizedString("The Apple TV installation service failed (%d, %d).", comment: "Device service error codes")
            return String(format: format, code, subcode)
        }
    }
}
