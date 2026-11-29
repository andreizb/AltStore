import Combine
import Darwin
import Foundation
import IDevice
import Security
import os

struct AppleTVConnection: Codable, Sendable {
    let name: String
    let deviceIdentifier: String
    let hostName: String
    let hostIdentity: String
    let pairing: Data

    private static let queue = DispatchQueue(label: "io.altstore.apple-tv", qos: .userInitiated)
    private static let keychainQuery = [
        kSecClass as String: kSecClassGenericPassword as String,
        kSecAttrService as String: "io.altstore.apple-tv",
        kSecAttrAccount as String: "pairing",
    ]

    static func saved() throws -> AppleTVConnection? {
        var query: [String: Any] = keychainQuery
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status != errSecItemNotFound else { return nil }
        try checkKeychain(status)
        guard let data = item as? Data else { throw AppleTVConnectionError.invalidDevice }
        return try PropertyListDecoder().decode(Self.self, from: data)
    }

    func save() throws {
        let data = try PropertyListEncoder().encode(self)
        let attributes = [kSecValueData as String: data]
        let result = SecItemUpdate(Self.keychainQuery as CFDictionary, attributes as CFDictionary)
        if result == errSecItemNotFound {
            var query: [String: Any] = Self.keychainQuery
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            try Self.checkKeychain(SecItemAdd(query as CFDictionary, nil))
        } else {
            try Self.checkKeychain(result)
        }
    }

    static func forget() throws {
        let result = SecItemDelete(keychainQuery as CFDictionary)
        if result != errSecItemNotFound { try checkKeychain(result) }
    }

    private static func checkKeychain(_ result: OSStatus) throws {
        guard result == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(result)) }
    }

    static func pair(_ endpoint: AppleTVEndpoint, requestPIN: @escaping @Sendable () async -> String?) async throws -> Self {
        try await perform {
            let host = "AltStore iPhone " + UUID().uuidString.prefix(8)
            var record: OpaquePointer?
            defer { if let record { rp_pairing_file_free(record) } }
            try check(rp_pairing_file_generate(host, &record))
            guard let record else { throw AppleTVConnectionError.invalidDevice }

            let pin = AppleTVPairingPIN(request: requestPIN)
            return try withTunnel(endpoint, host: host, record: record, pin: pin) { adapter, handshake in
                let udid = try deviceIdentifier(adapter, handshake)
                var bytes: UnsafeMutablePointer<UInt8>?
                var size: UInt = 0
                try check(rp_pairing_file_to_bytes(record, &bytes, &size))
                guard let bytes, size > 0 else { throw AppleTVConnectionError.invalidDevice }
                defer { idevice_data_free(bytes, size) }
                return Self(name: endpoint.name, deviceIdentifier: udid, hostName: endpoint.hostName,
                            hostIdentity: host, pairing: Data(bytes: bytes, count: Int(size)))
            }
        }
    }

    func install(_ file: URL, at endpoint: AppleTVEndpoint) async throws {
        guard endpoint.hostName.caseInsensitiveCompare(hostName) == .orderedSame else {
            throw AppleTVConnectionError.wrongDevice
        }
        try await Self.perform {
            var record: OpaquePointer?
            defer { if let record { rp_pairing_file_free(record) } }
            try pairing.withUnsafeBytes { bytes in
                try Self.check(rp_pairing_file_from_bytes(bytes.bindMemory(to: UInt8.self).baseAddress, UInt(bytes.count), &record))
            }
            guard let record else { throw AppleTVConnectionError.invalidDevice }
            try Self.withTunnel(endpoint, host: hostIdentity, record: record) { adapter, handshake in
                guard try Self.deviceIdentifier(adapter, handshake).caseInsensitiveCompare(deviceIdentifier) == .orderedSame else {
                    throw AppleTVConnectionError.wrongDevice
                }
                try DeviceInstaller.installSignedIPA(at: file, adapter: adapter, handshake: handshake)
            }
        }
    }

    private static func withTunnel<Value>(
        _ endpoint: AppleTVEndpoint, host: String, record: OpaquePointer, pin: AppleTVPairingPIN? = nil,
        _ work: (OpaquePointer, OpaquePointer) throws -> Value
    ) throws -> Value {
        var adapter: OpaquePointer?
        var handshake: OpaquePointer?
        defer {
            if let handshake { rsd_handshake_free(handshake) }
            if let adapter { adapter_free(adapter) }
        }

        // An empty response fails a pairing request. Reconnects never accept a new PIN.
        let pin = pin ?? AppleTVPairingPIN(request: { nil })
        let context = Unmanaged.passUnretained(pin).toOpaque()
        try endpoint.address.withUnsafeBytes { buffer in
            guard let address = buffer.bindMemory(to: idevice_sockaddr.self).baseAddress else {
                throw AppleTVConnectionError.invalidDevice
            }
            try Self.check(tunnel_create_rppairing(
                address, idevice_socklen_t(buffer.count), host, record, requestAppleTVPIN, context, &adapter, &handshake
            ))
        }

        guard let adapter, let handshake else { throw AppleTVConnectionError.invalidDevice }
        return try withExtendedLifetime(pin) { try work(adapter, handshake) }
    }

    private static func deviceIdentifier(_ adapter: OpaquePointer, _ handshake: OpaquePointer) throws -> String {
        var client: OpaquePointer?
        defer { if let client { lockdownd_client_free(client) } }
        try check(lockdownd_connect_rsd(adapter, handshake, &client))
        guard let client else { throw AppleTVConnectionError.invalidDevice }

        func read(_ key: String) throws -> String {
            var node: plist_t?
            defer { if let node { plist_free(node) } }
            try check(lockdownd_get_value(client, key, nil, &node))
            guard let node, let value = plist_get_string_ptr(node, nil) else { throw AppleTVConnectionError.invalidDevice }
            return String(cString: value)
        }

        guard try read("ProductType").hasPrefix("AppleTV") else { throw AppleTVConnectionError.wrongDevice }
        let identifier = try read("UniqueDeviceID")
        guard (20...64).contains(identifier.utf8.count), identifier.utf8.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) || $0 == 45
        }) else { throw AppleTVConnectionError.invalidDevice }
        return identifier
    }

    private static func perform<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: work)) }
        }
    }

    private static func check(_ error: UnsafeMutablePointer<IdeviceFfiError>?) throws {
        guard let error else { return }
        defer { idevice_error_free(error) }
        throw AppleTVConnectionError.service(error.pointee.code, error.pointee.sub_code)
    }
}

struct AppleTVEndpoint: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let address: Data
    let hostName: String
    let canPair: Bool
}

@MainActor
final class AppleTVDiscovery: NSObject, ObservableObject {
    @Published private(set) var endpoints: [AppleTVEndpoint] = []
    @Published private(set) var error: AppleTVConnectionError?

    private let manualBrowser = NetServiceBrowser()
    private let pairedBrowser = NetServiceBrowser()
    private var services: [NetService] = []

    func start() {
        stop()
        error = nil
        for (browser, type) in [(manualBrowser, "_remotepairing-manual-pairing._tcp."), (pairedBrowser, "_remotepairing._tcp.")] {
            browser.delegate = self
            browser.schedule(in: .main, forMode: .common)
            browser.searchForServices(ofType: type, inDomain: "local.")
        }
    }

    func stop() {
        for browser in [manualBrowser, pairedBrowser] {
            browser.delegate = nil
            browser.stop()
            browser.remove(from: .main, forMode: .common)
        }
        for service in services { stopResolving(service) }
        services.removeAll()
        endpoints.removeAll()
    }

    private func stopResolving(_ service: NetService) {
        service.delegate = nil
        service.stop()
        service.remove(from: .main, forMode: .common)
    }

    private func identifier(for service: NetService) -> String {
        [service.domain, service.type, service.name].joined(separator: "/")
    }
}

extension AppleTVDiscovery: @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        services.append(service)
        service.delegate = self
        service.schedule(in: .main, forMode: .common)
        service.resolve(withTimeout: 5)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        let id = identifier(for: service)
        endpoints.removeAll { $0.id == id }
        if let index = services.firstIndex(where: { identifier(for: $0) == id }) {
            stopResolving(services.remove(at: index))
        }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        error = .discovery
    }

    func netServiceDidResolveAddress(_ service: NetService) {
        guard let hostName = service.hostName, !hostName.isEmpty else { return }

        let supported = (service.addresses ?? []).filter { address in
            // A Darwin sockaddr begins with its length and address family.
            guard address.count >= 2, let length = address.first, Int(length) == address.count else { return false }
            let family = address[address.startIndex + 1]
            return (family == AF_INET && address.count == MemoryLayout<sockaddr_in>.size) ||
                (family == AF_INET6 && address.count == MemoryLayout<sockaddr_in6>.size)
        }
        guard let address = supported.first(where: { $0[$0.startIndex + 1] == AF_INET }) ?? supported.first else { return }

        let txt = service.txtRecordData().map { NetService.dictionary(fromTXTRecord: $0) } ?? [:]
        let name = txt["name"].flatMap { String(data: $0, encoding: .utf8) } ?? service.name
        let id = identifier(for: service)
        let canPair = service.type == "_remotepairing-manual-pairing._tcp."
        endpoints.removeAll { $0.id == id }
        endpoints.append(AppleTVEndpoint(id: id, name: name, address: address, hostName: hostName, canPair: canPair))
    }
}

private final class AppleTVPairingPIN {
    private let request: @Sendable () async -> String?
    private var response: UnsafeMutablePointer<CChar>?

    init(request: @escaping @Sendable () async -> String?) { self.request = request }

    deinit { free(response) }

    func read() -> UnsafePointer<CChar>? {
        // The C library calls synchronously on the worker thread. Keep the PIN buffer alive until it returns.
        let signal = DispatchSemaphore(value: 0)
        let response = OSAllocatedUnfairLock(initialState: "")
        let task = Task {
            let pin = await request() ?? ""
            response.withLock { $0 = pin.utf8.count == 6 && pin.utf8.allSatisfy { (48...57).contains($0) } ? pin : "" }
            signal.signal()
        }
        if signal.wait(timeout: .now() + 90) == .timedOut { task.cancel() }
        free(self.response)
        self.response = strdup(response.withLock { $0 })
        return self.response.map { UnsafePointer($0) }
    }
}

private func requestAppleTVPIN(_ context: UnsafeMutableRawPointer?) -> UnsafePointer<CChar>? {
    guard let context else { return nil }
    return Unmanaged<AppleTVPairingPIN>.fromOpaque(context).takeUnretainedValue().read()
}

enum AppleTVConnectionError: LocalizedError {
    case invalidDevice
    case wrongDevice
    case discovery
    case service(Int32, Int32)

    var errorDescription: String? {
        switch self {
        case .invalidDevice: String(localized: "Could not verify the Apple TV over its developer connection.")
        case .wrongDevice: String(localized: "The connected device does not match the paired Apple TV.")
        case .discovery: String(localized: "Could not browse the local network. Check AltStore’s Local Network permission.")
        case .service(let code, let detail): String(localized: "The Apple TV developer connection failed ((code), (detail)).")
        }
    }
}
