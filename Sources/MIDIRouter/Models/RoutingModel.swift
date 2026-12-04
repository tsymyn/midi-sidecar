import CoreMIDI
import MIDIEngine
import SwiftUI

enum EndpointKind: String, Codable {
    case physical, network, virtual

    var tint: Color {
        switch self {
        case .physical: .green
        case .network: .orange
        case .virtual: .purple
        }
    }
}

struct Endpoint: Identifiable, Equatable {
    var id: Int32
    var ref: MIDIEndpointRef
    var name: String
    var kind: EndpointKind
    var input: Bool
    var deviceKey: String
    var deviceName: String
    var portName: String
}

struct Node: Identifiable, Codable, Equatable {
    var id = UUID()
    var endpoint: Int32
    var name: String
    var kind: EndpointKind
    var input: Bool
    var position: CGPoint
    var deviceKey: String? = nil
    var deviceName: String? = nil
    var portName: String? = nil
}

struct DeviceCard: Identifiable {
    static let width: CGFloat = 288
    static let grid: CGFloat = 24

    var id: String
    var name: String
    var kind: EndpointKind
    var ports: [Node]
    var position: CGPoint { ports[0].position }
    var inputs: [Node] { ports.filter { !$0.input } }
    var outputs: [Node] { ports.filter(\.input) }
    var height: CGFloat { 100 + CGFloat(max(inputs.count, outputs.count)) * 24 }
    var rect: CGRect {
        CGRect(x: position.x - Self.width / 2, y: position.y - height / 2,
               width: Self.width, height: height)
    }
}

struct Link: Identifiable, Codable, Equatable {
    var id = UUID()
    var source: UUID
    var destination: UUID
    var flags = 0
    var transpose = 0
    var channel = 0
    var peerID: String? = nil
}

struct RoutingGraph: Codable, Equatable {
    var nodes: [Node] = []
    var links: [Link] = []

    mutating func reconcileRouterPorts(in endpoints: [Endpoint]) {
        let online = Set(endpoints.map(\.id))
        for endpoint in endpoints where endpoint.deviceKey == "router-app-input" || endpoint.deviceKey == "router-rtp" {
            let candidates = nodes.filter { node in
                guard node.input == endpoint.input else { return false }
                if node.endpoint == endpoint.id { return true }
                guard !online.contains(node.endpoint) else { return false }
                if endpoint.deviceKey == "router-rtp" {
                    return node.deviceKey == endpoint.deviceKey || Self.isLegacyRTP(node)
                }
                return node.deviceKey == endpoint.deviceKey || (node.kind == .virtual && node.name == endpoint.name)
            }
            merge(candidates, into: endpoint)
        }
        for index in nodes.indices where !online.contains(nodes[index].endpoint) && Self.isLegacyRTP(nodes[index]) {
            // Older builds mistook a second process's RTP bridge for a separate virtual device.
            nodes[index].deviceKey = "router-rtp"
            nodes[index].deviceName = "MIDI Router RTP"
            nodes[index].portName = "MIDI Router RTP"
            nodes[index].kind = .network
        }
        let linked = Set(links.flatMap { [$0.source, $0.destination] })
        for input in [false, true] {
            let offline = nodes.filter {
                $0.deviceKey == "router-rtp" && $0.input == input && !online.contains($0.endpoint)
            }
            if let saved = offline.first(where: { linked.contains($0.id) }) {
                merge(offline, into: Endpoint(id: saved.endpoint, ref: 0, name: saved.name, kind: .network,
                                              input: input, deviceKey: "router-rtp",
                                              deviceName: saved.deviceName ?? "MIDI Router RTP",
                                              portName: saved.portName ?? "MIDI Router RTP"))
            }
        }
        let retained = Set(links.flatMap { [$0.source, $0.destination] })
        nodes.removeAll { node in
            guard !online.contains(node.endpoint), !retained.contains(node.id) else { return false }
            return node.deviceKey == "router-rtp" || node.deviceKey == "router-app-input" ||
                (node.kind == .virtual && ["MIDI Router In", "Router verification"].contains(node.name))
        }
    }

    private static func isLegacyRTP(_ node: Node) -> Bool {
        node.kind == .virtual && node.name == "MIDI Router RTP"
    }

    private mutating func merge(_ candidates: [Node], into endpoint: Endpoint) {
        let linked = Set(links.flatMap { [$0.source, $0.destination] })
        guard var canonical = candidates.first(where: { linked.contains($0.id) }) ?? candidates.first,
              let index = nodes.firstIndex(where: { $0.id == canonical.id }) else { return }
        let aliases = Set(candidates.map(\.id))
        canonical.endpoint = endpoint.id
        canonical.name = endpoint.name
        canonical.kind = endpoint.kind
        canonical.deviceKey = endpoint.deviceKey
        canonical.deviceName = endpoint.deviceName
        canonical.portName = endpoint.portName
        nodes[index] = canonical
        guard aliases.count > 1 else { return }
        nodes.removeAll { aliases.contains($0.id) && $0.id != canonical.id }
        for index in links.indices {
            if aliases.contains(links[index].source) { links[index].source = canonical.id }
            if aliases.contains(links[index].destination) { links[index].destination = canonical.id }
        }
        var unique: [Link] = []
        for link in links {
            let merged = link.source == canonical.id || link.destination == canonical.id
            guard !merged || !unique.contains(where: {
                $0.source == link.source && $0.destination == link.destination &&
                $0.flags == link.flags && $0.transpose == link.transpose &&
                $0.channel == link.channel && $0.peerID == link.peerID
            }) else { continue }
            unique.append(link)
        }
        links = unique
    }

}

struct Timing {
    var total: UInt64 = 0
    var count: UInt64 = 0
    var samples: [Sample] = []

    struct Sample {
        var total: UInt64
        var count: UInt64
        var average: Double { routerMilliseconds(total) / Double(count) }
    }

    var average: Double? {
        let count = samples.reduce(0) { $0 + $1.count }
        guard count > 0 else { return nil }
        return routerMilliseconds(samples.reduce(0) { $0 + $1.total }) / Double(count)
    }
}

struct TimingPoint: Equatable {
    var value: Double
    var low: Double
    var high: Double

    var held: Self { Self(value: value, low: value, high: value) }
}

struct DeviceActivity: Equatable {
    var last: UInt64 = 0
    var clock: UInt64 = 0
    var cc: UInt64 = 0
    var channels: UInt16 = 0
    var latency: Double? = nil
    var timing: TimingPoint? = nil
    var jitter: Double? = nil

    static func recent(_ stamp: UInt64, now: UInt64) -> Bool {
        stamp > 0 && stamp <= now && routerMilliseconds(now - stamp) <= 300_000
    }
}

private struct VirtualDevice: Codable {
    var name: String
    var baseID: Int32
    var key: String { "router-virtual-\(baseID)" }
}

private struct VirtualPorts {
    var device: VirtualDevice
    var appInput: MIDIEndpointRef
    var appOutput: MIDIEndpointRef
    var slot: UInt32
}

@MainActor @Observable
final class RoutingModel {
    let network = NetworkSessions()
    let diagnostics = Diagnostics()
    private struct CableCounter {
        var slot: UInt32
        var edge: UInt32
        var link: Link
        var previous: UInt64
        var baselineTraffic: UInt64
    }

    private var cableCounters: [UUID: CableCounter] = [:]
    private(set) var cableAnimationTime = Date.now
    private(set) var activeCables: Set<UUID> = []
    private(set) var cablePulses: [UUID: [Date]] = [:]
    private(set) var graph: RoutingGraph
    private(set) var endpoints: [Endpoint] = []
    static let timingGraphCapacity = 120
    private(set) var timingGraphs: [String: [TimingPoint]] = [:]
    private(set) var peerPositions: [String: CGPoint] = [:]
    private(set) var peerActivity: [String: [Bool: DeviceActivity]] = [:]
    private(set) var activity: [Int32: DeviceActivity] = [:]
    private(set) var now: UInt64 = 0
    private(set) var active: Set<Int32> = []
    private(set) var received: [Int32: UInt64] = [:]
    private(set) var networkPacketsSent: UInt64 = 0
    private(set) var timings: [Int32: Timing] = [:]
    private(set) var status = ""
    private(set) var errors: UInt64 = 0
    private var virtualPorts: [String: VirtualPorts] = [:]
    private var virtualDevices: [VirtualDevice] = []
    private(set) var hiddenVirtualDevices: Set<String> = []
    private var outputSlots: [Int32: UInt32] = [:]
    private var slots: [MIDIEndpointRef: UInt32] = [:]
    private var failures = 0
    private var missingSince: [Int32: UInt64] = [:]
    private(set) var unstablePorts: Set<Int32> = []
    private var missingPorts: Set<Int32> = []
    private var lastDisappearance: [Int32: UInt64] = [:]
    private var ticks = 0
    private var running = false

    private let preferences: UserDefaults

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        if let data = preferences.data(forKey: "peerPositions") {
            peerPositions = (try? JSONDecoder().decode([String: CGPoint].self, from: data)) ?? [:]
        }
        let saved = preferences.data(forKey: "routingGraph")
        graph = saved.flatMap { try? JSONDecoder().decode(RoutingGraph.self, from: $0) } ?? RoutingGraph()
        hiddenVirtualDevices = Set(preferences.stringArray(forKey: "hiddenVirtualDevices") ?? [])
        if let data = preferences.data(forKey: "virtualDevices") {
            virtualDevices = (try? JSONDecoder().decode([VirtualDevice].self, from: data)) ?? []
        }
        migratePeerRoutes()
        let result = routerStart()
        running = result == 0
        if running {
            for device in virtualDevices { _ = openVirtualDevice(device) }
            refreshEndpoints()
            network.startBrowsing()
            Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled, let self else { return }
                    self.tick()
                }
            }
        } else {
            status = "Core MIDI error \(result)"
        }
    }

    func tick() {
        guard running else { return }
        diagnostics.record(network.status)
        ticks += 1
        if ticks % 10 == 0 { refreshEndpoints() }
        let now = routerTicks()
        self.now = now
        reconcilePeer()
        sampleCablePulses()
        network.sampleDelivery(now: now)
        let fiveMinutes = UInt64(300_000 / routerMilliseconds(1))
        let cutoff = now > fiveMinutes ? now - fiveMinutes : 0
        var meters = activity.mapValues { previous in
            var held = previous
            held.timing = previous.timing?.held
            return held
        }
        var peerMeters: [String: [Bool: DeviceActivity]] = [:]
        func sample(_ device: Endpoint, _ slot: UInt32) {
            let id = device.id
            let networkSlot = network.meterSlot(for: device.ref)
            let peer = NetworkSessions.peerID(device.deviceKey)
            let floor: UInt64
            if let peer {
                guard let activeFloor = network.activityFloor(for: peer) else {
                    meters.removeValue(forKey: id)
                    return
                }
                floor = activeFloor
            } else { floor = 0 }
            let channelCutoff = max(cutoff, floor)
            let reading: RouterMeter
            if !device.input, let networkSlot {
                reading = routerReadNetworkMeter(networkSlot, channelCutoff)
            } else {
                reading = routerReadMeter(slot, channelCutoff)
            }
            let last = reading.last
            guard last > 0, last >= floor else { meters.removeValue(forKey: id); return }
            if isRecent(last) { recent.insert(id) }
            let old = meters[id]
            let timing: RouterMeter
            if device.input, let networkSlot {
                timing = routerReadNetworkArrival(networkSlot)
            } else {
                timing = reading
            }
            let validTiming = timing.last > 0 && timing.last >= floor
            func signedMilliseconds(_ ticks: Int64) -> Double {
                routerMilliseconds(ticks.magnitude) * (ticks < 0 ? -1 : 1)
            }
            let value = signedMilliseconds(timing.timingOffset)
            let point = TimingPoint(value: value,
                                    low: timing.timingMin == Int64.max ? value : signedMilliseconds(timing.timingMin),
                                    high: timing.timingMax == Int64.min ? value : signedMilliseconds(timing.timingMax))
            let clock = max(old?.clock ?? 0, reading.clock)
            let cc = max(old?.cc ?? 0, reading.cc)
            meters[id] = DeviceActivity(last: last, clock: clock >= floor ? clock : 0,
                                       cc: cc >= floor ? cc : 0,
                                       channels: reading.channels,
                                       latency: reading.latency == 0 ? old?.latency : routerMilliseconds(reading.latency),
                                       timing: validTiming ? point : nil,
                                       jitter: validTiming ? routerMilliseconds(timing.jitter) : nil)
            if let peer, let meter = meters[id] {
                peerMeters[peer, default: [:]][device.input] = meter
            }
        }
        var recent: Set<Int32> = []
        var counts: [Int32: UInt64] = [:]
        func isRecent(_ last: UInt64) -> Bool {
            last > 0 && last <= now && routerMilliseconds(now - last) < 1500
        }
        var newTimings = timings
        var errorCount: UInt64 = 0
        for device in endpoints where device.input {
            guard let slot = slots[device.ref] else { continue }
            counts[device.id] = routerInputLists(slot)
            sample(device, slot)
            var total: UInt64 = 0
            var count: UInt64 = 0
            var failed: UInt64 = 0
            routerRead(slot, &total, &count, &failed)
            errorCount += failed
            var timing = newTimings[device.id] ?? Timing()
            if count > timing.count && total >= timing.total {
                timing.samples.append(.init(total: total - timing.total, count: count - timing.count))
                if timing.samples.count > 48 { timing.samples.removeFirst() }
            }
            timing.total = total
            timing.count = count
            newTimings[device.id] = timing
        }
        for device in endpoints where !device.input {
            if let slot = network.meterSlot(for: device.ref) {
                var last: UInt64 = 0
                var lists: UInt64 = 0
                var sent: UInt64 = 0
                routerNetworkActivity(slot, &last, &lists, &sent)
                counts[device.id] = lists
                sample(device, 0)
                if slot == 0, networkPacketsSent != sent { networkPacketsSent = sent }
            } else if let slot = outputSlots[device.id] {
                sample(device, UInt32(RouterCapacity) + slot)
            }
        }
        if peerMeters != peerActivity { peerActivity = peerMeters }
        if activity != meters { activity = meters }
        updateTimingGraphs()
        if received != counts { received = counts }
        if active != recent { active = recent }
        timings = newTimings
        errors = errorCount
    }

    private func updateTimingGraphs() {
        let local = cards.map { card in
            ("device:" + card.id, card.ports.compactMap { activity[$0.endpoint] })
        }
        let remote = peerActivity.map { ("peer:" + $0.key, [$0.value[true]].compactMap { $0 }) }
        var graphs: [String: [TimingPoint]] = [:]
        for (key, meters) in local + remote {
            var history = timingGraphs[key] ?? []
            let valid = meters.filter { $0.timing != nil }
            let latest = valid.max(by: { $0.last < $1.last })?.timing
            guard var point = latest ?? history.last?.held else { continue }
            if let low = valid.compactMap({ $0.timing?.low }).min() { point.low = min(point.low, low) }
            if let high = valid.compactMap({ $0.timing?.high }).max() { point.high = max(point.high, high) }
            history.append(point)
            if history.count > Self.timingGraphCapacity { history.removeFirst() }
            graphs[key] = history
        }
        if graphs != timingGraphs { timingGraphs = graphs }
    }

    func createVirtualDevice(named proposed: String) -> String? {
        let name = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 64 else { return "Enter a name up to 64 UTF-8 bytes." }
        guard !virtualDevices.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }),
              !cards.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            return "A device with this name already exists."
        }
        var id: Int32 = 0
        repeat { id = .random(in: 0x5600_0000...0x56FF_FFFE) }
        while virtualDevices.contains(where: { abs($0.baseID - id) < 2 })
            || endpoints.contains(where: { $0.id == id || $0.id == id + 1 })
        let device = VirtualDevice(name: name, baseID: id)
        if let error = openVirtualDevice(device) { return error }
        virtualDevices.append(device)
        saveVirtualDevices()
        refreshEndpoints()
        return nil
    }

    private func openVirtualDevice(_ device: VirtualDevice) -> String? {
        guard running else { return "Core MIDI is unavailable." }
        let used = Set(slots.values).union(virtualPorts.values.map(\.slot))
        guard let slot = (1..<UInt32(RouterCapacity)).first(where: { !used.contains($0) }) else {
            return "No MIDI input slots are available."
        }
        var appInput: MIDIEndpointRef = 0
        var appOutput: MIDIEndpointRef = 0
        let status = routerVirtualPorts("\(device.name) In" as CFString, "\(device.name) Out" as CFString,
                                        device.baseID, slot, &appInput, &appOutput)
        guard status == noErr else { return "Core MIDI could not create the ports (\(status))." }
        virtualPorts[device.key] = VirtualPorts(device: device, appInput: appInput, appOutput: appOutput, slot: slot)
        return nil
    }

    func removeVirtualDevice(_ card: DeviceCard) {
        guard card.kind == .virtual else { return }
        let ids = Set(card.ports.map(\.id))
        let endpointIDs = Set(card.ports.map(\.endpoint))
        var next = graph
        next.nodes.removeAll { ids.contains($0.id) }
        next.links.removeAll { ids.contains($0.source) || ids.contains($0.destination) }
        commit(next, undo: nil, label: "Remove Virtual Device")
        if let ports = virtualPorts.removeValue(forKey: card.id) {
            routerSetRoutes(ports.slot, nil, 0)
            slots.removeValue(forKey: ports.appInput)
            MIDIEndpointDispose(ports.appInput)
            MIDIEndpointDispose(ports.appOutput)
            virtualDevices.removeAll { $0.key == card.id }
            saveVirtualDevices()
        } else {
            hiddenVirtualDevices.insert(card.id)
            preferences.set(hiddenVirtualDevices.sorted(), forKey: "hiddenVirtualDevices")
        }
        endpoints.removeAll { endpointIDs.contains($0.id) }
        refreshEndpoints()
    }

    func showHiddenVirtualDevices() {
        hiddenVirtualDevices.removeAll()
        preferences.set([], forKey: "hiddenVirtualDevices")
        refreshEndpoints()
    }

    func disconnectAll(undo: UndoManager?) {
        var next = graph
        next.links.removeAll()
        commit(next, undo: undo, label: "Disconnect All")
    }

    private func saveVirtualDevices() {
        if let data = try? JSONEncoder().encode(virtualDevices) {
            preferences.set(data, forKey: "virtualDevices")
        }
    }

    func refreshEndpoints() {
        let inputs = (0..<MIDIGetNumberOfSources()).map { MIDIGetSource($0) }
        let outputs = (0..<MIDIGetNumberOfDestinations()).map { MIDIGetDestination($0) }
        let appInput = routerAppInput()
        let ports = virtualPorts.values.sorted { $0.device.name.localizedStandardCompare($1.device.name) == .orderedAscending }
        let owned = Set(ports.flatMap { [$0.appInput, $0.appOutput] })
        let actual = (([appInput] + inputs.filter { !owned.contains($0) } + ports.map(\.appInput))
            .compactMap { endpoint($0, input: true) }
            + (outputs.filter { $0 != appInput && !owned.contains($0) } + ports.map(\.appOutput))
            .compactMap { endpoint($0, input: false) })
            .filter { !hiddenVirtualDevices.contains($0.deviceKey) }
        let time = routerTicks()
        let actualIDs = Set(actual.map(\.id))
        let previouslyMissing = missingPorts
        for endpoint in actual {
            if let gone = lastDisappearance.removeValue(forKey: endpoint.id),
               routerMilliseconds(time - gone) < 10_000 {
                unstablePorts.insert(endpoint.id)
            }
            missingSince.removeValue(forKey: endpoint.id)
            missingPorts.remove(endpoint.id)
        }
        var found = actual
        for endpoint in endpoints where !actualIDs.contains(endpoint.id) {
            let first = missingSince[endpoint.id] ?? time
            missingSince[endpoint.id] = first
            lastDisappearance[endpoint.id] = first
            missingPorts.insert(endpoint.id)
            if routerMilliseconds(time - first) < 1000,
               NetworkSessions.peerID(endpoint.deviceKey) == nil { found.append(endpoint) }
        }
        let actualOutputs = actual.filter { !$0.input }
        let outputIDs = Set(actualOutputs.map(\.id))
        outputSlots = outputSlots.filter { outputIDs.contains($0.key) }
        var usedOutputs = Set(outputSlots.values)
        for output in actualOutputs where outputSlots[output.id] == nil {
            guard let slot = (1...UInt32(RouterCapacity)).first(where: { !usedOutputs.contains($0) }) else { break }
            routerResetOutputMeter(slot)
            outputSlots[output.id] = slot
            usedOutputs.insert(slot)
        }
        let inputsOnline = Set(actual.filter(\.input).map(\.ref))
        for ref in Array(slots.keys) where !inputsOnline.contains(ref) {
            let slot = slots.removeValue(forKey: ref)!
            routerSetRoutes(slot, nil, 0)
            routerDisconnect(ref)
        }
        let oldSlots = slots
        if actual.contains(where: { $0.ref == appInput }) { slots[appInput] = 0 }
        for port in ports { slots[port.appInput] = port.slot }
        failures = 0
        var used = Set(slots.values)
        for device in actual where device.input && slots[device.ref] == nil {
            guard let slot = (1..<UInt32(RouterCapacity)).first(where: { !used.contains($0) }),
                  routerConnect(slot, device.ref) == 0 else {
                failures += 1
                continue
            }
            slots[device.ref] = slot
            if let networkSlot = network.meterSlot(for: device.ref) { routerBindNetworkIngress(slot, networkSlot) }
            used.insert(slot)
            timings.removeValue(forKey: device.id)
        }
        if endpoints != found || slots != oldSlots || missingPorts != previouslyMissing {
            endpoints = found
            synchronizeNodes()
            applyRoutes()
        }
        status = failures == 0 ? "" : "\(failures) inputs could not be monitored"
    }

    private func endpoint(_ ref: MIDIEndpointRef, input: Bool) -> Endpoint? {
        var id: Int32 = 0
        var offline: Int32 = 0
        guard ref != 0, MIDIObjectGetIntegerProperty(ref, kMIDIPropertyUniqueID, &id) == 0 else { return nil }
        if let managed = virtualPorts.values.first(where: { $0.appInput == ref || $0.appOutput == ref }) {
            return Endpoint(id: id, ref: ref, name: managed.device.name, kind: .virtual, input: input,
                            deviceKey: managed.device.key, deviceName: managed.device.name,
                            portName: input ? "From apps" : "To apps")
        }
        MIDIObjectGetIntegerProperty(ref, kMIDIPropertyOffline, &offline)
        guard offline == 0 else { return nil }
        var entity: MIDIEntityRef = 0
        MIDIEndpointGetEntity(ref, &entity)
        var name: Unmanaged<CFString>?
        MIDIObjectGetStringProperty(ref, kMIDIPropertyDisplayName, &name)
        let displayName = name.map { $0.takeRetainedValue() as String } ?? "MIDI endpoint \(id)"
        var device: MIDIDeviceRef = 0
        if entity != 0 { MIDIEntityGetDevice(entity, &device) }
        var owner: Unmanaged<CFString>?
        if device != 0 { MIDIObjectGetStringProperty(device, kMIDIPropertyDriverOwner, &owner) }
        let driver = owner.map { ($0.takeRetainedValue() as String).lowercased() } ?? ""
        let kind: EndpointKind
        if network.meterSlot(for: ref) != nil {
            kind = .network
        } else if ref == routerAppInput() {
            kind = .virtual
        } else if driver.contains("network") || driver.contains("rtp") {
            kind = .network
        } else if entity == 0 || driver.contains("iac") || driver.contains("virtual") {
            kind = .virtual
        } else {
            kind = .physical
        }
        var deviceUID: Int32 = 0
        if device != 0 { MIDIObjectGetIntegerProperty(device, kMIDIPropertyUniqueID, &deviceUID) }
        let peer = network.peerForEndpoint(ref)
        let isRouterNetwork = network.endpoints.contains(ref) || peer != nil
        let key: String
        if ref == routerAppInput() {
            key = "router-app-input"
        } else if let peer {
            key = NetworkSessions.peerKey(peer)
        } else if isRouterNetwork {
            key = "router-rtp"
        } else if deviceUID != 0 {
            key = "device-\(deviceUID)"
        } else {
            key = "port-\(id)"
        }
        func objectName(_ object: MIDIObjectRef) -> String? {
            guard object != 0 else { return nil }
            var value: Unmanaged<CFString>?
            MIDIObjectGetStringProperty(object, kMIDIPropertyName, &value)
            return value.map { $0.takeRetainedValue() as String }.flatMap { $0.isEmpty ? nil : $0 }
        }
        let deviceName = peer != nil ? displayName : isRouterNetwork ? network.name : objectName(device) ?? displayName
        let portName = objectName(ref) ?? displayName
        return Endpoint(id: id, ref: ref, name: displayName, kind: kind, input: input,
                        deviceKey: key, deviceName: deviceName, portName: portName)
    }

    private func peerPorts(id: String, label: String, graph: inout RoutingGraph) -> [Node] {
        let key = NetworkSessions.peerKey(id)
        let existing = graph.nodes.filter { $0.deviceKey == key }
        if existing.count == 2 { return existing }
        let used = Set(graph.nodes.map(\.endpoint)).union(endpoints.map(\.id))
        var base: Int32
        if let port = existing.first {
            base = port.input ? port.endpoint : port.endpoint - 1
        } else {
            repeat { base = .random(in: 0x5700_0000...0x57FF_FFFE) }
            while used.contains(base) || used.contains(base + 1)
        }
        for input in [true, false] where !existing.contains(where: { $0.input == input }) {
            graph.nodes.append(Node(endpoint: input ? base : base + 1, name: label, kind: .network,
                                    input: input, position: .zero, deviceKey: key, deviceName: label))
        }
        return graph.nodes.filter { $0.deviceKey == key }
    }

    private func migratePeerRoutes() {
        var next = graph
        let original = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        for index in next.links.indices {
            guard let id = next.links[index].peerID else { continue }
            for isSource in [true, false] {
                let nodeID = isSource ? next.links[index].source : next.links[index].destination
                guard let old = original[nodeID], old.deviceKey == "router-rtp" else { continue }
                let ports = peerPorts(id: id, label: id.components(separatedBy: "._apple-midi").first ?? id, graph: &next)
                guard let port = ports.first(where: { $0.input == isSource }) else { continue }
                if isSource { next.links[index].source = port.id } else { next.links[index].destination = port.id }
            }
        }
        guard next != graph else { return }
        graph = next
        if let data = try? JSONEncoder().encode(graph) { preferences.set(data, forKey: "routingGraph") }
    }

    var canvasPeers: [NetworkSessions.Discovered] {
        let discovered = network.discovered
        var known = Set(discovered.map(\.id))
        let linked = Set(graph.links.flatMap { [$0.source, $0.destination] })
        let offline = graph.nodes.compactMap { node -> NetworkSessions.Discovered? in
            guard linked.contains(node.id), let id = NetworkSessions.peerID(node.deviceKey ?? ""),
                  known.insert(id).inserted else { return nil }
            return .offline(id: id, name: node.deviceName ?? node.name)
        }
        return discovered + offline
    }

    func isPeerWired(_ id: String) -> Bool {
        let ports = Set(graph.nodes.filter { $0.deviceKey == NetworkSessions.peerKey(id) }.map(\.id))
        return graph.links.contains { ports.contains($0.source) || ports.contains($0.destination) }
    }

    func networkPort(input: Bool, for peer: NetworkSessions.Discovered) -> Node? {
        var next = graph
        let port = peerPorts(id: peer.id, label: peer.label, graph: &next).first { $0.input == input }
        commit(next, undo: nil, label: "")
        return port
    }

    func startNetwork() {
        network.start()
        refreshEndpoints()
    }

    func stopNetwork() {
        network.stop()
        refreshEndpoints()
        applyRoutes()
    }

    private func reconcilePeer() {
        let linked = Set(graph.links.flatMap { [$0.source, $0.destination] })
        var wanted: [String: Int32] = [:]
        for port in graph.nodes where linked.contains(port.id) {
            guard let key = port.deviceKey, let peer = NetworkSessions.peerID(key) else { continue }
            wanted[peer] = port.input ? port.endpoint : port.endpoint - 1
        }
        if network.reconcilePeers(wanted: wanted) { refreshEndpoints() }
        network.connectPreparedPeers(subscribedSources: Set(slots.keys))
    }

    var cards: [DeviceCard] { cards(in: graph) }

    private func cards(in graph: RoutingGraph) -> [DeviceCard] {
        let groups = Dictionary(grouping: graph.nodes) { $0.deviceKey ?? "port-\($0.endpoint)" }
        var seen: Set<String> = []
        return graph.nodes.compactMap { node in
            let key = node.deviceKey ?? "port-\(node.endpoint)"
            guard seen.insert(key).inserted, let ports = groups[key] else { return nil }
            let label = key == "router-rtp" ? network.peerLabel ?? network.name : node.deviceName ?? node.name
            return DeviceCard(id: key, name: label, kind: node.kind, ports: ports)
        }
    }

    func isOnline(_ node: Node) -> Bool {
        endpoints.contains { $0.id == node.endpoint && $0.input == node.input }
    }

    private func synchronizeNodes() {
        var next = graph
        let managedKeys = Set(virtualDevices.map(\.key))
        let hidden = Set(next.nodes.filter {
            guard let key = $0.deviceKey else { return false }
            return hiddenVirtualDevices.contains(key) || (key.hasPrefix("router-virtual-") && !managedKeys.contains(key))
        }.map(\.id))
        next.nodes.removeAll { hidden.contains($0.id) }
        next.links.removeAll { hidden.contains($0.source) || hidden.contains($0.destination) }
        next.reconcileRouterPorts(in: endpoints)
        for endpoint in endpoints {
            if let index = next.nodes.firstIndex(where: { $0.endpoint == endpoint.id }) {
                next.nodes[index].deviceKey = endpoint.deviceKey
                next.nodes[index].deviceName = endpoint.deviceName
                next.nodes[index].portName = endpoint.portName
                next.nodes[index].kind = endpoint.kind
            } else {
                let position = next.nodes.first(where: { $0.deviceKey == endpoint.deviceKey })?.position
                    ?? nextPosition(in: next)
                next.nodes.append(Node(endpoint: endpoint.id, name: endpoint.name, kind: endpoint.kind,
                                       input: endpoint.input, position: position, deviceKey: endpoint.deviceKey,
                                       deviceName: endpoint.deviceName, portName: endpoint.portName))
            }
        }
        commit(next, undo: nil, label: "")
    }

    private func nextPosition(in graph: RoutingGraph) -> CGPoint {
        let occupied = cards(in: graph).map(\.rect)
        for index in 0...occupied.count * 3 {
            let point = CGPoint(x: 168 + index % 3 * 336, y: 120 + index / 3 * 192)
            let area = CGRect(x: point.x - 145, y: point.y - 76, width: 290, height: 152)
            if !occupied.contains(where: { $0.intersects(area) }) { return point }
        }
        return CGPoint(x: 168, y: snap((occupied.map(\.maxY).max() ?? 0) + 120))
    }

    private func snap(_ value: CGFloat) -> CGFloat {
        (value / DeviceCard.grid).rounded() * DeviceCard.grid
    }

    func move(_ device: DeviceCard, to position: CGPoint, undo: UndoManager?) {
        let ids = Set(device.ports.map(\.id))
        var next = graph
        for index in next.nodes.indices where ids.contains(next.nodes[index].id) {
            next.nodes[index].position = CGPoint(x: snap(position.x), y: snap(position.y))
        }
        commit(next, undo: undo, label: "Move Device")
    }

    func movePeer(_ id: String, to position: CGPoint, undo: UndoManager?) {
        var next = peerPositions
        next[id] = CGPoint(x: snap(position.x), y: snap(position.y))
        setPeerPositions(next, undo: undo, label: "Move Network Peer")
    }

    private func setPeerPositions(_ next: [String: CGPoint], undo: UndoManager?, label: String) {
        guard next != peerPositions else { return }
        let previous = peerPositions
        undo?.registerUndo(withTarget: self) { [weak undo] model in
            MainActor.assumeIsolated { model.setPeerPositions(previous, undo: undo, label: label) }
        }
        undo?.setActionName(label)
        peerPositions = next
        if let data = try? JSONEncoder().encode(next) { preferences.set(data, forKey: "peerPositions") }
    }

    func cleanUp(byName: Bool, reset: Bool = false, undo: UndoManager?) {
        var next = graph
        if reset {
            setPeerPositions([:], undo: undo, label: "Reset Canvas")
            next.links.removeAll()
            let online = Set(endpoints.map(\.id))
            next.nodes.removeAll { !online.contains($0.endpoint) }
        }
        let devices = cards(in: next).sorted {
            if byName { return $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            let rowA = ($0.position.y / 72).rounded(), rowB = ($1.position.y / 72).rounded()
            return rowA == rowB ? $0.position.x < $1.position.x : rowA < rowB
        }
        var positions: [UUID: CGPoint] = [:]
        var top: CGFloat = 48
        for start in stride(from: 0, to: devices.count, by: 3) {
            let row = devices[start..<min(start + 3, devices.count)]
            for (column, device) in row.enumerated() {
                let position = CGPoint(x: CGFloat(168 + column * 336), y: snap(top + device.height / 2))
                for port in device.ports { positions[port.id] = position }
            }
            top = snap(top + (row.map(\.height).max() ?? 0) + 72)
        }
        for index in next.nodes.indices {
            if let position = positions[next.nodes[index].id] { next.nodes[index].position = position }
        }
        let label = reset ? "Reset Canvas" : "Clean Up Canvas"
        commit(next, undo: undo, label: label)
    }

    func link(_ a: UUID, _ b: UUID, replacing id: UUID? = nil, peerID: String? = nil, undo: UndoManager?) {
        guard let first = graph.nodes.first(where: { $0.id == a }),
              let second = graph.nodes.first(where: { $0.id == b }),
              first.input != second.input else { return }
        guard first.deviceKey == nil || first.deviceKey != second.deviceKey ||
                (first.deviceKey != "router-rtp" && NetworkSessions.peerID(first.deviceKey ?? "") == nil) else { return }
        let binding = peerID
        let source = first.input ? a : b
        let destination = first.input ? b : a
        guard !graph.links.contains(where: { $0.source == source && $0.destination == destination && $0.id != id }),
              graph.links.filter({ $0.source == source && $0.id != id }).count < RouterFanout else { return }
        var next = graph
        if let index = next.links.firstIndex(where: { $0.id == id }) {
            next.links[index].source = source
            next.links[index].destination = destination
            next.links[index].peerID = binding
        } else {
            next.links.append(Link(source: source, destination: destination, peerID: binding))
        }
        commit(next, undo: undo, label: id == nil ? "Connect" : "Move Connection")
    }

    func removeLink(_ id: UUID, undo: UndoManager?) {
        var next = graph
        next.links.removeAll { $0.id == id }
        commit(next, undo: undo, label: "Delete Connection")
    }

    func update(_ link: Link, undo: UndoManager?) {
        guard let index = graph.links.firstIndex(where: { $0.id == link.id }) else { return }
        var next = graph
        next.links[index] = link
        commit(next, undo: undo, label: "Edit Connection")
    }

    private func commit(_ next: RoutingGraph, undo: UndoManager?, label: String) {
        guard graph != next else { return }
        let previous = graph
        undo?.registerUndo(withTarget: self) { [weak undo] model in
            MainActor.assumeIsolated {
                model.commit(previous, undo: undo, label: label)
                model.synchronizeNodes()
            }
        }
        undo?.setActionName(label)
        graph = next
        if let data = try? JSONEncoder().encode(next) { preferences.set(data, forKey: "routingGraph") }
        if previous.links != next.links {
            reconcilePeer()
            applyRoutes()
        }
    }

    private func sampleCablePulses() {
        let now = Date.now
        var animation = cablePulses
        var active: Set<UUID> = []
        for (id, var counter) in cableCounters {
            let traffic = routerCableActivity(counter.slot, counter.edge)
            if traffic != counter.baselineTraffic && DeviceActivity.recent(traffic, now: self.now) {
                active.insert(id)
            }
            let count = routerCablePulses(counter.slot, counter.edge)
            let delta = count &- counter.previous
            guard delta > 0 else { continue }
            counter.previous = count
            cableCounters[id] = counter
            let additions = (0..<Int(min(delta, 3))).map { now.addingTimeInterval(Double($0) * 0.025) }
            animation[id] = Array(((animation[id] ?? []) + additions).suffix(24))
        }
        if animation != cablePulses { cablePulses = animation }
        if active != activeCables { activeCables = active }
        if !animation.isEmpty { cableAnimationTime = now }
    }

    private func applyRoutes() {
        let byID = Dictionary(graph.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var activeCounters: [UUID: CableCounter] = [:]
        for source in endpoints where source.input {
            guard let slot = slots[source.ref] else { continue }
            let routed = graph.links.compactMap { link -> (Link, RouterRoute)? in
                let sourceNode = byID[link.source]
                guard !missingPorts.contains(source.id), sourceNode?.endpoint == source.id,
                      let target = byID[link.destination],
                      let output = endpoints.first(where: { !$0.input && $0.id == target.endpoint }),
                      !missingPorts.contains(output.id)
                else { return nil }
                let publish = virtualPorts[output.deviceKey]?.appOutput == output.ref
                let flags = link.flags | (publish ? PublishVirtualSource : 0)
                return (link, RouterRoute(destination: output.ref, flags: UInt32(flags),
                                          transpose: Int32(link.transpose), channel: UInt32(link.channel),
                                          meter: outputSlots[output.id] ?? 0))
            }
            for (index, item) in routed.enumerated() {
                let link = item.0
                let edge = UInt32(index)
                if let old = cableCounters[link.id], old.slot == slot, old.edge == edge, old.link == link {
                    activeCounters[link.id] = old
                } else {
                    activeCounters[link.id] = CableCounter(slot: slot, edge: edge, link: link,
                                                          previous: routerCablePulses(slot, edge),
                                                          baselineTraffic: routerCableActivity(slot, edge))
                }
            }
            let routes = routed.map { $0.1 }
            routes.withUnsafeBufferPointer { routerSetRoutes(slot, $0.baseAddress, UInt32($0.count)) }
        }
        cablePulses = cablePulses.filter { activeCounters[$0.key]?.link == cableCounters[$0.key]?.link && activeCounters[$0.key] != nil }
        activeCables = activeCables.filter { activeCounters[$0]?.link == cableCounters[$0]?.link && activeCounters[$0] != nil }
        cableCounters = activeCounters
    }
}
