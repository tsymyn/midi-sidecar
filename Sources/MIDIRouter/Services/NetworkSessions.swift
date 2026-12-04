import CoreMIDI
import Darwin
import Foundation
import Network
import MIDIEngine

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
        var interfaces: [String] = []
        fileprivate var alternatives: [Data] = []

        static func offline(id: String, name: String) -> Self {
            Self(id: id, name: name, host: "", isLocal: false, address: Data(), available: false)
        }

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
    struct PeerSession {
        fileprivate var transport: RTPMIDITransport
        fileprivate var generation: UUID
        fileprivate var addresses: [Data]
        fileprivate var failureSince: Date?
        fileprivate var needsConnection: Bool
        fileprivate var activityFloor: UInt64
        var status: String
        var connected: Bool { status.hasPrefix("Connected") }
    }

    private(set) var peerSessions: [String: PeerSession] = [:]
    private var retryAfter: [String: Date] = [:]
    private(set) var errorNotice = ""
    private(set) var deliveryNotices: [String: String] = [:]
    private(set) var peersWithTraffic: Set<String> = []
    var name = UserDefaults.standard.string(forKey: "networkSessionName") ?? "MIDI Router RTP"
    private var transport: RTPMIDITransport?
    private var advertised: NetService?
    private var browser: NWBrowser?
    private var missing: [String: Task<Void, Never>] = [:]
    private var lostAt: [String: Date] = [:]
    private var present: Set<String> = []
    private var discoveryInterfaces: [String: [String]] = [:]
    private var resolving: Set<String> = []
    private var services: [String: NetService] = [:]
    private var generation = UUID()

    private var connectedName: String?
    var peerLabel: String? { connectedName }

    var source: MIDIEndpointRef? { transport?.endpoints.first }

    var destination: MIDIEndpointRef? { transport?.destination }

    var endpoints: Set<MIDIEndpointRef> { Set(transport?.endpoints ?? []) }

    static let peerKeyPrefix = "router-peer:"
    static func peerKey(_ id: String) -> String { peerKeyPrefix + id }
    static func peerID(_ key: String) -> String? {
        key.hasPrefix(peerKeyPrefix) ? String(key.dropFirst(peerKeyPrefix.count)) : nil
    }

    func peerForEndpoint(_ ref: MIDIEndpointRef) -> String? {
        peerSessions.first { $0.value.transport.endpoints.contains(ref) }?.key
    }

    func meterSlot(for ref: MIDIEndpointRef) -> UInt32? {
        if endpoints.contains(ref) { return 0 }
        return peerSessions.values.first { $0.transport.endpoints.contains(ref) }?.transport.meterSlot
    }

    func activityFloor(for peerID: String) -> UInt64? {
        guard let session = peerSessions[peerID], session.connected,
              discovered.contains(where: { $0.id == peerID && $0.available }) else { return nil }
        let handshake = routerNetworkFirstObserved(session.transport.meterSlot, UInt32(NetworkHandshake))
        guard handshake > 0 else { return nil }
        return max(handshake, session.activityFloor)
    }

    func sampleDelivery(now: UInt64) {
        var notices: [String: String] = [:]
        var traffic: Set<String> = []
        let sessions = peerSessions.map { id, session in
            (id, discovered.first(where: { $0.id == id })?.label ?? id, session.transport.meterSlot)
        }
        for (id, label, slot) in sessions + (active ? [("listener", name, UInt32(0))] : []) {
            let stats = routerNetworkDelivery(slot)
            let connected = routerNetworkFirstObserved(slot, UInt32(NetworkHandshake))
            if let floor = id == "listener" ? (connected > 0 ? connected : nil) : activityFloor(for: id),
               stats.lastSent >= floor || routerNetworkLastCoreMIDI(slot) >= floor {
                traffic.insert(id)
            }
            guard stats.lastLoss > 0 else { continue }
            if stats.lastSent > stats.lastLoss, now > stats.lastLoss,
               routerMilliseconds(now - stats.lastLoss) >= 2000 { continue }
            if let existing = deliveryNotices[id] {
                notices[id] = existing
                continue
            }
            let reason: String
            switch Int(stats.lastLossKind) {
            case NetworkNoPeer: reason = "the peer was disconnected"
            case NetworkQueueFull: reason = "the send queue filled up"
            default: reason = "UDP rejected the send (" + String(cString: strerror(stats.midiError)) + ")"
            }
            notices[id] = "\(label): MIDI was dropped because \(reason)."
        }
        if deliveryNotices != notices { deliveryNotices = notices }
        if peersWithTraffic != traffic { peersWithTraffic = traffic }
    }

    func startupSnapshot(peerID: String? = nil) -> [String: Any]? {
        let slot = peerID.flatMap { peerSessions[$0]?.transport.meterSlot } ?? (peerID == nil && active ? 0 : nil)
        guard let slot else { return nil }
        let connected = routerNetworkFirstObserved(slot, UInt32(NetworkHandshake))
        guard connected > 0 else { return ["handshakeComplete": false] }
        func elapsed(_ stage: Int) -> Any {
            let observed = routerNetworkFirstObserved(slot, UInt32(stage))
            guard observed >= connected else { return NSNull() }
            return routerMilliseconds(observed - connected)
        }
        return ["handshakeComplete": true, "firstPacketAfterHandshakeMs": elapsed(NetworkFirstPacket),
                "firstMIDIAfterHandshakeMs": elapsed(NetworkFirstEvent),
                "firstClockAfterHandshakeMs": elapsed(NetworkFirstClock),
                "firstCoreMIDIAfterHandshakeMs": elapsed(NetworkFirstCoreMIDI),
                "firstCoreMIDIClockAfterHandshakeMs": elapsed(NetworkFirstCoreMIDIClock)]
    }

    func deliverySnapshot(peerID: String? = nil) -> [String: Any]? {
        let slot = peerID.flatMap { peerSessions[$0]?.transport.meterSlot } ?? (peerID == nil && active ? 0 : nil)
        guard let slot else { return nil }
        let stats = routerNetworkDelivery(slot)
        return ["udpSent": stats.sent, "midiSendFailures": stats.midiFailures,
                "controlSendFailures": stats.controlFailures, "droppedWhileDisconnected": stats.noPeerDrops,
                "droppedWhileQueueFull": stats.queueDrops, "lastMIDIErrno": stats.midiError,
                "lastControlErrno": stats.controlError]
    }

    func reconcilePeers(wanted: [String: Int32]) -> Bool {
        var changed = false
        for id in Array(peerSessions.keys) where wanted[id] == nil {
            peerSessions.removeValue(forKey: id)?.transport.stop()
            changed = true
        }
        retryAfter = retryAfter.filter { wanted[$0.key] != nil }
        for (id, baseID) in wanted where peerSessions[id] == nil {
            if let retry = retryAfter[id], retry > .now { continue }
            guard let peer = discovered.first(where: { $0.id == id && $0.available }) else { continue }
            let used = Set(peerSessions.values.map { $0.transport.meterSlot })
            guard let slot = (1..<UInt32(RouterNetworkCapacity)).first(where: { !used.contains($0) }) else {
                errorNotice = "The RTP-MIDI session limit was reached."
                retryAfter[id] = Date.now.addingTimeInterval(5)
                break
            }
            let token = UUID()
            do {
                let session = try RTPMIDITransport(name: "MIDI Sidecar", port: 0, baseID: baseID,
                                                   meterSlot: slot, endpointName: peer.label,
                                                   allowsIncoming: false) { [weak self] status, _ in
                    Task { @MainActor in
                        guard let self, var session = self.peerSessions[id], session.generation == token else { return }
                        if session.connected && !status.hasPrefix("Connected") {
                            session.activityFloor = routerTicks()
                        }
                        session.status = status
                        session.failureSince = session.connected ? nil : session.failureSince ?? .now
                        self.peerSessions[id] = session
                        if status == "Invitation declined" ||
                            status.hasPrefix("Could not bind") {
                            self.errorNotice = "\(peer.label): \(status)"
                        }
                    }
                }
                peerSessions[id] = PeerSession(transport: session, generation: token, addresses: [peer.address] + peer.alternatives,
                                                failureSince: .now, needsConnection: true, activityFloor: routerTicks(),
                                                status: "Connecting")
                changed = true
            } catch {
                errorNotice = "\(peer.label): \(error.localizedDescription)"
                retryAfter[id] = Date.now.addingTimeInterval(5)
            }
        }
        return changed
    }

    // Invite only after Core MIDI is subscribed and the routing table is installed.
    func connectPreparedPeers(subscribedSources: Set<MIDIEndpointRef>) {
        for (id, var session) in peerSessions where session.needsConnection {
            guard let source = session.transport.endpoints.first, subscribedSources.contains(source) else { continue }
            guard let address = session.addresses.first else { continue }
            session.needsConnection = false
            peerSessions[id] = session
            let label = discovered.first(where: { $0.id == id })?.label ?? id
            session.transport.connect(address: address, alternatives: Array(session.addresses.dropFirst()), name: label)
        }
    }

    func startBrowsing() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: "_apple-midi._udp", domain: "local."), using: .udp)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated { self?.updateServices(results) }
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                MainActor.assumeIsolated { self?.errorNotice = "Bonjour browsing unavailable. Check Local Network permission." }
            }
        }
        browser.start(queue: .main)
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let self else { return }
                for (id, session) in self.peerSessions {
                    if let failed = session.failureSince, Date.now.timeIntervalSince(failed) >= 90 {
                        self.peerSessions[id]?.failureSince = .now
                        session.transport.restart()
                    }
                }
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
            errorNotice = "Enter a session name up to 63 UTF-8 bytes."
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
                    if status.hasPrefix("Could not bind") {
                        self.errorNotice = status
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

        } catch {
            errorNotice = error.localizedDescription
        }
    }

    func restart() {
        status = "Restarting RTP-MIDI…"
        transport?.restart()
    }

    func stop() {
        generation = UUID()
        advertised?.stop()
        advertised = nil
        connectedName = nil
        transport?.stop()
        transport = nil
        active = false
        status = ""
    }

    private func key(_ service: NetService) -> String {
        "\(service.name).\(service.type)\(service.domain)"
    }

    private static func interfaceLabel(_ interface: NWInterface) -> String {
        let name = interface.name
        if ["utun", "tun", "tap", "feth", "bridge"].contains(where: { name.hasPrefix($0) }) {
            return "Virtual"
        }
        switch interface.type {
        case .wifi: return "Wi-Fi"
        case .wiredEthernet:
            let speed = routerInterfaceLinkSpeed(UInt32(interface.index))
            if speed >= 1_000_000_000 {
                let gigabits = Double(speed) / 1_000_000_000
                return gigabits.formatted(.number.precision(.fractionLength(0...2))) + "GbE"
            }
            if speed >= 1_000_000 { return "\(speed / 1_000_000)MbE" }
            return "Ethernet"
        case .loopback: return "This Mac"
        case .cellular: return "Cellular"
        case .other: return "Virtual"
        @unknown default: return "Virtual"
        }
    }

    private func updateServices(_ results: Set<NWBrowser.Result>) {
        var found: [String: NetService] = [:]
        var interfacesByID: [String: Set<String>] = [:]
        var labelsByInterface: [NWInterface: String] = [:]
        func label(_ interface: NWInterface) -> String {
            if let cached = labelsByInterface[interface] { return cached }
            let value = Self.interfaceLabel(interface)
            labelsByInterface[interface] = value
            return value
        }
        for result in results {
            guard case let .service(name, type, domain, interface) = result.endpoint else { continue }
            let normalizedType = type.hasSuffix(".") ? type : type + "."
            let service = NetService(domain: domain, type: normalizedType, name: name)
            let id = key(service)
            found[id] = service
            interfacesByID[id, default: []].formUnion(result.interfaces.map(label))
            if let interface { interfacesByID[id, default: []].insert(label(interface)) }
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
                    self.peerSessions[id]?.activityFloor = routerTicks()
                }
                self.missing.removeValue(forKey: id)
            }
        }
        present = next
        discoveryInterfaces = interfacesByID.mapValues { $0.sorted() }
        for index in discovered.indices {
            if let labels = discoveryInterfaces[discovered[index].id], discovered[index].interfaces != labels {
                discovered[index].interfaces = labels
            }
        }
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
        errorNotice = "Could not advertise the session over Bonjour."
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
        let previous = discovered.first(where: { $0.id == id })
        let prior = previous?.address
        let address = prior.flatMap { addresses.contains($0) ? $0 : nil } ?? first
        var host = (sender.hostName ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if host.lowercased().hasSuffix(".local") { host.removeLast(6) }
        let ipv4 = address.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self).sin_addr.s_addr }
        missing.removeValue(forKey: id)?.cancel()
        let unstable = lostAt.removeValue(forKey: id).map { Date.now.timeIntervalSince($0) < 10 } ?? false
        var peer = Discovered(id: id, name: sender.name, host: host,
                              isLocal: Self.localAddresses().contains(ipv4), address: address,
                              unstable: unstable, interfaces: discoveryInterfaces[id] ?? [],
                              alternatives: addresses.filter { $0 != address })
        if let index = discovered.firstIndex(where: { $0.id == id }) {
            peer.unstable = peer.unstable || discovered[index].unstable
            discovered[index] = peer
        } else {
            discovered.append(peer)
        }
        let candidates = [peer.address] + peer.alternatives
        if var current = peerSessions[id] {
            let returned = previous?.available == false
            let sawTrafficWhileMissing = routerNetworkLastPacket(current.transport.meterSlot) >= current.activityFloor
            let reconnect = returned && !sawTrafficWhileMissing
            if reconnect || Set(current.addresses) != Set(candidates) {
                current.addresses = candidates
                if reconnect {
                    current.activityFloor = routerTicks()
                    current.status = "Reconnecting"
                }
                if !current.needsConnection {
                    current.transport.connect(address: peer.address, alternatives: peer.alternatives, name: peer.label,
                                              force: reconnect)
                }
                peerSessions[id] = current
            }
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
