import Darwin
import Foundation

@MainActor
final class PairingPortDiscovery: NSObject {
    private let browser = NetServiceBrowser()
    private var services: [NetService] = []
    private var timeout: Task<Void, Never>?
    private var result: CheckedContinuation<UInt16?, Never>?
    private let addresses = localAddresses()
    private let excludedPort: UInt16?

    static var hasLocalDevVPNInterface: Bool {
        var address = in_addr()
        guard inet_pton(AF_INET, "10.7.1.1", &address) == 1 else { return false }
        return withUnsafeBytes(of: address) { localAddresses(tunnelInterfacesOnly: true).contains(Data($0)) }
    }

    private init(excludedPort: UInt16?) {
        self.excludedPort = excludedPort
    }

    static func localPort(excluding port: UInt16? = nil) async -> UInt16? {
        let discovery = PairingPortDiscovery(excludedPort: port)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { result in
                if Task.isCancelled || discovery.addresses.isEmpty {
                    result.resume(returning: nil)
                    return
                }
                discovery.start(result)
            }
        } onCancel: {
            Task { @MainActor in discovery.finish(nil) }
        }
    }

    private func start(_ result: CheckedContinuation<UInt16?, Never>) {
        self.result = result
        browser.delegate = self
        browser.schedule(in: .main, forMode: .common)
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.finish(nil)
        }
        browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
    }

    private func finish(_ port: UInt16?) {
        guard let result else { return }
        self.result = nil
        timeout?.cancel()
        timeout = nil
        browser.delegate = nil
        browser.stop()
        for service in services {
            service.delegate = nil
            service.stop()
        }
        services.removeAll()
        result.resume(returning: port)
    }
}

extension PairingPortDiscovery: @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard result != nil else { return }
        services.append(service)
        service.delegate = self
        service.schedule(in: .main, forMode: .common)
        service.resolve(withTimeout: 3)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        finish(nil)
    }

    func netServiceDidResolveAddress(_ service: NetService) {
        guard let port = UInt16(exactly: service.port), port != 0, port != excludedPort,
              service.addresses?.compactMap(addressBytes).contains(where: addresses.contains) == true else { return }
        finish(port)
    }
}

private func localAddresses(tunnelInterfacesOnly: Bool = false) -> Set<Data> {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let list else { return [] }
    defer { freeifaddrs(list) }

    var addresses = Set<Data>()
    var entry: UnsafeMutablePointer<ifaddrs>? = list
    while let current = entry {
        entry = current.pointee.ifa_next
        if tunnelInterfacesOnly {
            guard let name = current.pointee.ifa_name, String(cString: name).hasPrefix("utun") else { continue }
        }
        if let addr = current.pointee.ifa_addr,
           let address = addressBytes(Data(bytes: addr, count: Int(addr.pointee.sa_len))) {
            addresses.insert(address)
        }
    }
    return addresses
}

private func addressBytes(_ address: Data) -> Data? {
    address.withUnsafeBytes { bytes in
        guard bytes.count >= MemoryLayout<sockaddr>.size else { return nil }
        let family = bytes.loadUnaligned(as: sockaddr.self).sa_family
        switch Int32(family) {
        case AF_INET where bytes.count >= MemoryLayout<sockaddr_in>.size:
            let raw = bytes.loadUnaligned(as: sockaddr_in.self).sin_addr
            return withUnsafeBytes(of: raw) { Data($0) }
        case AF_INET6 where bytes.count >= MemoryLayout<sockaddr_in6>.size:
            let raw = bytes.loadUnaligned(as: sockaddr_in6.self).sin6_addr
            return withUnsafeBytes(of: raw) { Data($0) }
        default:
            return nil
        }
    }
}
