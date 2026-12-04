import CoreMIDI
import Darwin
import Foundation
import Network

@MainActor @Observable
final class NetworkSessions: NSObject, @preconcurrency NetServiceDelegate {
    struct Discovered: Identifiable {
        var id: String
        var name: String
        var host: String
        var isLocal: Bool
        fileprivate var address: Data
        var available = true
        var unstable = false

        var label: String {
            let app = ["Playback", "Ableton Live", "Live"].first {
                name.compare($0, options: .caseInsensitive) == .orderedSame
                    || name.lowercased().hasPrefix($0.lowercased() + " on ")
            }
            let device = host.isEmpty ? name : host
            if isLocal { return "\(app ?? device) (local)" }
            if let app, !host.isEmpty { return "\(app) on \(host)" }
            return device
        }
    }

    private(set) var discovered: [Discovered] = []
    private(set) var status = ""
    private(set) var active = false
    private(set) var selected: Discovered?
    var name = UserDefaults.standard.string(forKey: "networkSessionName") ?? "MIDI Router RTP"
    private var transport: RTPMIDITransport?
    private var advertised: NetService?
    private var browser: NWBrowser?
    private var missing: [String: Task<Void, Never>] = [:]
    private var lostAt: [String: Date] = [:]
    private var present: Set<String> = []
    private var resolving: Set<String> = []
    private var services: [String: NetService] = [:]
    private var generation = UUID()
    private var retryTask: Task<Void, Never>?
    private var failureSince: Date?

    private var connectedName: String?
    var peerLabel: String? { selected?.label ?? connectedName }

    var source: MIDIEndpointRef? { transport?.endpoints.first }

    var destination: MIDIEndpointRef? { transport?.destination }

    var endpoints: Set<MIDIEndpointRef> { Set(transport?.endpoints ?? []) }

    func startBrowsing() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: "_apple-midi._udp", domain: "local."), using: .udp)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated { self?.updateServices(results) }
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                MainActor.assumeIsolated { self?.status = "Bonjour browsing unavailable. Check Local Network permission." }
            }
        }
        browser.start(queue: .main)
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let self else { return }
                for id in self.present.subtracting(self.resolving) {
                    guard let old = self.services[id] else { continue }
                    let refreshed = NetService(domain: old.domain, type: old.type, name: old.name)
                    old.stop()
                    self.resolve(refreshed, id: id)
                }
            }
        }
    }

    func start() {
        guard !active else { return }
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.utf8.count <= 63 else {
            status = "Enter a session name up to 63 UTF-8 bytes."
            return
        }
        let generation = UUID()
        self.generation = generation
        do {
            let transport = try RTPMIDITransport(name: label, port: 0) { [weak self] status, connectedName in
                Task { @MainActor in
                    guard let self, self.generation == generation else { return }
                    self.status = status
                    self.connectedName = connectedName
                    if status.hasPrefix("Connected") {
                        self.failureSince = nil
                    } else if self.selected != nil && self.failureSince == nil {
                        self.failureSince = .now
                    }
                }
            }
            self.transport = transport
            active = true
            name = label
            UserDefaults.standard.set(label, forKey: "networkSessionName")
            status = "Listening on UDP \(transport.port)"
            let advertisement = NetService(domain: "local.", type: "_apple-midi._udp.", name: label, port: Int32(transport.port))
            advertisement.delegate = self
            advertised = advertisement
            advertisement.publish()
            startBrowsing()
            retryTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                    guard !Task.isCancelled, let self else { return }
                    if let failed = self.failureSince, Date.now.timeIntervalSince(failed) >= 90 {
                        self.restart()
                    }
                }
            }
        } catch {
            status = error.localizedDescription
        }
    }

    func connect(_ peer: Discovered) {
        guard let transport else { return }
        selected = peer
        failureSince = .now
        status = "Connecting to \(peer.label)…"
        transport.connect(address: peer.address, name: peer.label)
    }

    func disconnect() {
        selected = nil
        connectedName = nil
        failureSince = nil
        transport?.disconnect()
    }

    func restart() {
        failureSince = selected == nil ? nil : .now
        status = "Restarting RTP-MIDI…"
        transport?.restart()
    }

    func stop() {
        generation = UUID()
        retryTask?.cancel()
        retryTask = nil
        advertised?.stop()
        advertised = nil
        selected = nil
        connectedName = nil
        failureSince = nil
        transport?.stop()
        transport = nil
        active = false
        status = ""
    }

    private func key(_ service: NetService) -> String {
        "\(service.name).\(service.type)\(service.domain)"
    }

    private func updateServices(_ results: Set<NWBrowser.Result>) {
        var found: [String: NetService] = [:]
        for result in results {
            guard case let .service(name, type, domain, _) = result.endpoint else { continue }
            let normalizedType = type.hasSuffix(".") ? type : type + "."
            let service = NetService(domain: domain, type: normalizedType, name: name)
            found[key(service)] = service
        }
        let next = Set(found.keys)
        for id in present.subtracting(next) {
            services.removeValue(forKey: id)?.stop()
            resolving.remove(id)
            lostAt[id] = .now
            missing[id]?.cancel()
            missing[id] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                if let index = self.discovered.firstIndex(where: { $0.id == id }) {
                    self.discovered[index].available = false
                }
                self.missing.removeValue(forKey: id)
            }
        }
        present = next
        for (id, service) in found where services[id] == nil {
            resolve(service, id: id)
        }
    }

    private func resolve(_ service: NetService, id: String) {
        services[id] = service
        resolving.insert(id)
        service.delegate = self
        service.resolve(withTimeout: 5)
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        let id = key(sender)
        if services[id] === sender { resolving.remove(id) }
    }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        guard advertised === sender else { return }
        status = "Could not advertise the session over Bonjour."
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        let id = key(sender)
        guard services[id] === sender else { return }
        resolving.remove(id)
        guard !(sender.name == advertised?.name && sender.port == Int(transport?.port ?? 0)),
              let addresses = sender.addresses?.filter({ data in
                  data.count >= MemoryLayout<sockaddr_in>.size &&
                  data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self).sin_family } == AF_INET
              }), let first = addresses.first else { return }
        let prior = discovered.first(where: { $0.id == id })?.address
        let address = prior.flatMap { addresses.contains($0) ? $0 : nil } ?? first
        var host = (sender.hostName ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if host.lowercased().hasSuffix(".local") { host.removeLast(6) }
        let ipv4 = address.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self).sin_addr.s_addr }
        missing.removeValue(forKey: id)?.cancel()
        let unstable = lostAt.removeValue(forKey: id).map { Date.now.timeIntervalSince($0) < 10 } ?? false
        var peer = Discovered(id: id, name: sender.name, host: host,
                              isLocal: Self.localAddresses().contains(ipv4), address: address,
                              unstable: unstable)
        if let index = discovered.firstIndex(where: { $0.id == id }) {
            peer.unstable = peer.unstable || discovered[index].unstable
            discovered[index] = peer
        } else {
            discovered.append(peer)
        }
        if let current = selected, current.id == id {
            if current.address != address { connect(peer) }
            else { selected = peer }
        }
    }

    private static func localAddresses() -> Set<UInt32> {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var addresses: Set<UInt32> = []
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let item = current {
            if let address = item.pointee.ifa_addr, address.pointee.sa_family == AF_INET {
                addresses.insert(address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    $0.pointee.sin_addr.s_addr
                })
            }
            current = item.pointee.ifa_next
        }
        return addresses
    }
}
