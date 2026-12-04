import CoreMIDI
import Darwin
import Foundation
import MIDIEngine

private extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ number: T) {
        var bytes = number.bigEndian
        Swift.withUnsafeBytes(of: &bytes) { append(contentsOf: $0) }
    }

    func integer<T: FixedWidthInteger>(_ index: Int, as: T.Type = T.self) -> T {
        self[index..<(index + MemoryLayout<T>.size)].reduce(0) { ($0 << 8) | T($1) }
    }
}

final class RTPMIDITransport {
    private struct Address: Equatable {
        var ip: UInt32
        var port: UInt16

        init(_ address: sockaddr_in) { ip = address.sin_addr.s_addr; port = address.sin_port.bigEndian }
        init(ip: UInt32, port: UInt16) { self.ip = ip; self.port = port }

        var socketAddress: sockaddr_in {
            sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                        sin_port: port.bigEndian, sin_addr: in_addr(s_addr: ip), sin_zero: (0,0,0,0,0,0,0,0))
        }
    }

    private struct Peer {
        var control: Address
        var data: Address?
        var ssrc: UInt32
        var token: UInt32
        var name: String
        var initiated: Bool
        var lastSeen: UInt64
        var nextSync: UInt64 = 0
        var receiveSequence: UInt16?
        var clockOffset: Int64?
    }

    private let queue = DispatchQueue(label: "local.network-midi.rtp", qos: .userInteractive)
    private let pending = DispatchSemaphore(value: 128)
    private let name: String
    let meterSlot: UInt32
    private let allowsIncoming: Bool
    private let localSSRC = UInt32.random(in: 1...UInt32.max)
    private var source: MIDIEndpointRef = 0
    private(set) var destination: MIDIEndpointRef = 0
    private var sockets: [Int32] = []
    private var socketGeneration = UUID()
    private var readers: [DispatchSourceRead] = []
    private var timer: DispatchSourceTimer?
    private var stopped = false
    private var restarting = false
    private var peer: Peer?
    private var unreachableAddress: Address?
    private var target: (addresses: [Address], index: Int, label: String)?
    private var sequence = UInt16.random(in: .min ... .max)
    private var lastError = ""
    private let update: (String, String?) -> Void
    private(set) var port: UInt16 = 0

    init(name: String, port: UInt16, baseID: Int32 = 0x4E4D5250, meterSlot: UInt32 = 0,
         endpointName: String? = nil, allowsIncoming: Bool = true, update: @escaping (String, String?) -> Void) throws {
        self.name = name
        self.update = update
        self.meterSlot = meterSlot
        self.allowsIncoming = allowsIncoming
        routerResetNetworkArrival(meterSlot)
        // Keep the same virtual endpoints during transport repair.
        let status = routerNetworkPorts((endpointName ?? name) as CFString, baseID, meterSlot, &source, &destination) { [weak self] word, timestamp in
            self?.enqueue(word: word, timestamp: timestamp)
        }
        guard status == noErr else { throw Failure(message: "Core MIDI port error \(status)") }
        do {
            try startSockets(preferred: port)
        } catch {
            MIDIEndpointDispose(source)
            MIDIEndpointDispose(destination)
            throw error
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.service() }
        self.timer = timer
        timer.resume()
    }

    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    var endpoints: [MIDIEndpointRef] { [source, destination] }

    func connect(address: Data, alternatives: [Data] = [], name: String, force: Bool = false) {
        var addresses: [Address] = []
        for data in [address] + alternatives {
            guard data.count >= MemoryLayout<sockaddr_in>.size else { continue }
            let socket = data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
            guard socket.sin_family == AF_INET, (1..<UInt16.max).contains(socket.sin_port.bigEndian) else { continue }
            let candidate = Address(socket)
            if !addresses.contains(candidate) { addresses.append(candidate) }
        }
        guard !addresses.isEmpty else { return }
        let candidates = addresses
        queue.async {
            if !force, let current = self.peer?.control, let index = candidates.firstIndex(of: current), self.target != nil {
                self.target = (candidates, index, name)
                return
            }
            self.leave()
            self.target = (candidates, 0, name)
            self.service()
        }
    }

    private func advanceAddress() {
        guard var target, target.addresses.count > 1 else { return }
        target.index = (target.index + 1) % target.addresses.count
        self.target = target
    }

    func disconnect() {
        queue.async {
            self.target = nil
            self.leave()
            self.service()
        }
    }

    func stop() {
        queue.sync {
            leave()
            stopped = true
            timer?.cancel()
            timer = nil
            closeSockets()
        }
        MIDIEndpointDispose(source)
        MIDIEndpointDispose(destination)
    }

    func restart() {
        queue.async {
            guard !self.stopped, !self.restarting else { return }
            self.restarting = true
            self.leave()
            self.closeSockets {
                self.restarting = false
                guard !self.stopped else { return }
                do { try self.startSockets(preferred: self.port) }
                catch { self.report(error.localizedDescription) }
                self.service()
            }
        }
    }

    private func startSockets(preferred: UInt16) throws {
        let candidates = preferred == 0 ? (0..<24).map { _ in UInt16.random(in: 5004...59998) } : [preferred]
        for candidate in candidates {
            let control = Self.bindUDP(candidate)
            guard control >= 0 else { continue }
            let data = Self.bindUDP(candidate + 1)
            guard data >= 0 else { close(control); continue }
            port = candidate
            sockets = [control, data]
            let generation = UUID()
            socketGeneration = generation
            readers = sockets.enumerated().map { index, fd in
                let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                reader.setEventHandler { [weak self] in
                    guard let self, self.socketGeneration == generation else { return }
                    self.read(fd, dataPort: index == 1)
                }
                reader.setCancelHandler { _ = close(fd) }
                reader.resume()
                return reader
            }
            return
        }
        throw Failure(message: "Could not bind two consecutive UDP ports")
    }

    private static func bindUDP(_ port: UInt16) -> Int32 {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return -1 }
        var address = Address(ip: INADDR_ANY, port: port).socketAddress
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { close(fd); return -1 }
        return fd
    }

    private func closeSockets(completion: (() -> Void)? = nil) {
        socketGeneration = UUID()
        let closed = DispatchGroup()
        for (reader, fd) in zip(readers, sockets) {
            closed.enter()
            reader.setCancelHandler {
                _ = close(fd)
                closed.leave()
            }
            reader.cancel()
        }
        readers = []
        sockets = []
        if let completion { closed.notify(queue: queue, execute: completion) }
    }

    private func report(_ status: String) {
        guard status != lastError else { return }
        lastError = status
        update(status, peer?.data == nil ? nil : peer?.name)
    }

    private var clock: UInt64 { DispatchTime.now().uptimeNanoseconds / 100_000 }

    private func service() {
        guard sockets.count == 2 else { return }
        let now = clock
        if let current = peer {
            let timeout: UInt64 = current.data == nil || current.ssrc == 0 ? 120_000 : 650_000
            if now - current.lastSeen >= timeout || unreachableAddress == current.control {
                leave()
                advanceAddress()
            }
        }
        if peer == nil, let target {
            peer = Peer(control: target.addresses[target.index], ssrc: 0, token: .random(in: 1...UInt32.max),
                        name: target.label, initiated: true, lastSeen: now)
        }
        guard let current = peer else {
            report("Listening on UDP \(port)")
            return
        }
        if current.ssrc == 0 {
            sendCommand("IN", token: current.token, to: current.control, dataPort: false)
        } else if current.data == nil && current.initiated {
            sendCommand("IN", token: current.token,
                        to: Address(ip: current.control.ip, port: current.control.port + 1), dataPort: true)
        } else if let data = current.data, current.initiated && now >= current.nextSync {
            sync(count: 0, now, 0, 0, to: data)
            peer?.nextSync = now + (current.clockOffset == nil ? 10_000 : 100_000)
        }
        report(current.data == nil ? "Connecting to \(current.name)…" : "Connected to \(current.name)")
    }

    private func leave() {
        routerResetNetworkArrival(meterSlot)
        if let peer, peer.ssrc != 0, sockets.count == 2 {
            sendCommand("BY", token: peer.token, to: peer.control, dataPort: false)
        }
        peer = nil
        unreachableAddress = nil
    }

    @discardableResult
    private func send(_ data: Data, to endpoint: Address, dataPort: Bool, midi: Bool = false) -> Bool {
        let failure = UInt32(midi ? NetworkMIDIFailure : NetworkControlFailure)
        guard sockets.count == 2 else {
            routerNetworkRecordFailure(meterSlot, failure, ENOTCONN)
            return false
        }
        let fd = sockets[dataPort ? 1 : 0]
        var address = endpoint.socketAddress
        let sent = data.withUnsafeBytes { bytes in
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        if sent != data.count {
            let error = sent < 0 ? errno : EIO
            routerNetworkRecordFailure(meterSlot, failure, error)
            if let current = peer, current.initiated, target?.addresses.count ?? 0 > 1,
               endpoint == current.control || endpoint == current.data ||
                   (endpoint.ip == current.control.ip && endpoint.port == current.control.port + 1),
               [ENETUNREACH, EHOSTUNREACH, ENETDOWN, EHOSTDOWN, EADDRNOTAVAIL].contains(error) {
                unreachableAddress = current.control
            }
        }
        return sent == data.count
    }

    private func sendCommand(_ command: String, token: UInt32, to address: Address, dataPort: Bool) {
        var bytes = Data([0xFF, 0xFF])
        bytes.append(contentsOf: command.utf8)
        bytes.appendBE(UInt32(2))
        bytes.appendBE(token)
        bytes.appendBE(localSSRC)
        if command == "OK" || command == "IN" { bytes.append(contentsOf: name.utf8.prefix(63)); bytes.append(0) }
        send(bytes, to: address, dataPort: dataPort)
    }

    private func sync(count: UInt8, _ a: UInt64, _ b: UInt64, _ c: UInt64, to destination: Address) {
        var bytes = Data([0xFF, 0xFF, 0x43, 0x4B])
        bytes.appendBE(localSSRC)
        bytes.append(contentsOf: [count, 0, 0, 0])
        for clock in [a, b, c] { bytes.appendBE(clock) }
        send(bytes, to: destination, dataPort: true)
    }

    private func read(_ fd: Int32, dataPort: Bool) {
        var bytes = [UInt8](repeating: 0, count: 4096)
        for _ in 0..<64 {
            var from = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let size = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &bytes, bytes.count, 0, $0, &length) }
            }
            guard size > 0 else { return }
            let packet = Data(bytes.prefix(size))
            let address = Address(from)
            if packet.count >= 4 && packet[0] == 0xFF && packet[1] == 0xFF {
                control(packet, from: address, dataPort: dataPort)
            } else if dataPort, peer?.data == address {
                receiveMIDI(packet)
            }
        }
    }

    private func control(_ bytes: Data, from address: Address, dataPort: Bool) {
        let command = String(decoding: bytes[2..<4], as: UTF8.self)
        let now = clock
        if command == "CK", dataPort, bytes.count >= 36, let current = peer,
           current.data == address, bytes.integer(4, as: UInt32.self) == current.ssrc {
            let a: UInt64 = bytes.integer(12), b: UInt64 = bytes.integer(20), c: UInt64 = bytes.integer(28)
            guard a <= UInt64(Int64.max) / 2, b <= UInt64(Int64.max) / 2, c <= UInt64(Int64.max) / 2 else { return }
            peer?.lastSeen = now
            switch bytes[8] {
            case 0: sync(count: 1, a, now, 0, to: address)
            case 1 where a <= now && now - a < 100_000:
                peer?.clockOffset = Int64((a + now) / 2) - Int64(b)
                sync(count: 2, a, b, now, to: address)
            case 2 where a <= c:
                peer?.clockOffset = Int64(b) - Int64((a + c) / 2)
            default: break
            }
            return
        }
        guard bytes.count >= 16, bytes.integer(4, as: UInt32.self) == 2 else { return }
        let token: UInt32 = bytes.integer(8), ssrc: UInt32 = bytes.integer(12)
        let label = String(decoding: bytes.dropFirst(16).prefix(while: { $0 != 0 }), as: UTF8.self)
        switch command {
        case "IN":
            guard allowsIncoming else {
                sendCommand("NO", token: token, to: address, dataPort: dataPort)
                return
            }
            if !dataPort && peer == nil {
                peer = Peer(control: address, ssrc: ssrc, token: token, name: label.isEmpty ? "RTP-MIDI peer" : label,
                            initiated: false, lastSeen: now)
            }
            guard let current = peer, !current.initiated, current.control.ip == address.ip,
                  current.ssrc == ssrc, current.token == token,
                  dataPort ? current.data == nil || current.data == address : current.control == address else {
                sendCommand("NO", token: token, to: address, dataPort: dataPort)
                return
            }
            if dataPort { establishDataPort(address) }
            peer?.lastSeen = now
            sendCommand("OK", token: token, to: address, dataPort: dataPort)
            report(dataPort ? "Connected to \(current.name)" : "Connecting to \(current.name)…")
        case "OK":
            guard let current = peer, current.initiated, current.token == token,
                  address.ip == current.control.ip else { return }
            if dataPort {
                guard address.port == current.control.port + 1, current.ssrc == ssrc else { return }
                establishDataPort(address)
            } else {
                guard current.control == address, current.ssrc == 0 else { return }
                peer?.ssrc = ssrc
            }
            peer?.lastSeen = now
            service()
        case "BY", "NO":
            guard let current = peer, current.token == token,
                  current.control == address || current.data == address,
                  command == "NO" || current.ssrc == ssrc else { return }
            peer = nil
            routerResetNetworkArrival(meterSlot)
            report(command == "NO" ? "Invitation declined" : "Peer disconnected")
        default: break
        }
    }

    private func establishDataPort(_ address: Address) {
        if peer?.data == nil {
            routerNetworkResetIngress(meterSlot)
            routerNetworkObserved(meterSlot, UInt32(NetworkHandshake))
        }
        peer?.data = address
    }

    private func enqueue(word: UInt32, timestamp: UInt64) {
        let status = UInt8(truncatingIfNeeded: word >> 16)
        guard let length = Self.messageLength(status) else { return }
        guard pending.wait(timeout: .now()) == .success else {
            routerNetworkRecordFailure(meterSlot, UInt32(NetworkQueueFull), 0)
            return
        }
        let queued = routerTicks()
        queue.async {
            defer { self.pending.signal() }
            guard !self.stopped else { return }
            guard let address = self.peer?.data else {
                routerNetworkRecordFailure(self.meterSlot, UInt32(NetworkNoPeer), 0)
                return
            }
            var packet = Data([0x80, 0xE1])
            self.sequence &+= 1
            packet.appendBE(self.sequence)
            let now = self.clock
            let host = routerTicks()
            let future = timestamp > host ? min(routerMilliseconds(timestamp - host) * 10, 600_000) : 0
            packet.appendBE(UInt32(truncatingIfNeeded: now + UInt64(future)))
            packet.appendBE(self.localSSRC)
            packet.append(UInt8(length))
            packet.append(status)
            if length >= 2 { packet.append(UInt8(truncatingIfNeeded: word >> 8)) }
            if length == 3 { packet.append(UInt8(truncatingIfNeeded: word)) }
            if self.send(packet, to: address, dataPort: true, midi: true) {
                routerNetworkMarkSent(self.meterSlot, routerTicks() - queued)
            }
        }
    }

    private func receiveMIDI(_ packet: Data) {
        guard packet.count >= 13, packet[0] == 0x80, packet[1] & 0x7F == 0x61,
              let current = peer, packet.integer(8, as: UInt32.self) == current.ssrc else { return }
        let sequence: UInt16 = packet.integer(2)
        if let previous = current.receiveSequence, Int16(bitPattern: sequence &- previous) <= 0 { return }
        routerNetworkObserved(meterSlot, UInt32(NetworkFirstPacket))
        peer?.receiveSequence = sequence
        peer?.lastSeen = clock
        let header = packet[12]
        var index = 13
        var length = Int(header & 15)
        if header & 0x80 != 0 {
            guard packet.count > index else { return }
            length = (length << 8) | Int(packet[index]); index += 1
        }
        let end = index + length
        guard end <= packet.count else { return }
        var deltaNeeded = header & 0x20 != 0
        var running: UInt8?
        var delta: Int64 = 0
        let remoteTimestamp: UInt32 = packet.integer(4)
        let nowClock = clock
        let base: Int64 = current.clockOffset.map {
            let remoteNow = UInt32(truncatingIfNeeded: Int64(nowClock) - $0)
            return Int64(Int32(bitPattern: remoteTimestamp &- remoteNow))
        } ?? 0
        let hostTicks = routerTicks()
        let ticksPerUnit = 0.1 / routerMilliseconds(1)
        while index < end {
            if deltaNeeded {
                var value: Int64 = 0
                var complete = false
                for _ in 0..<4 where index < end {
                    let byte = packet[index]; index += 1
                    value = (value << 7) | Int64(byte & 127)
                    if byte & 128 == 0 { complete = true; break }
                }
                guard complete, index < end else { return }
                delta += value
            }
            let explicit = packet[index] & 128 != 0
            guard let status = explicit ? packet[index] : running else { return }
            if explicit { index += 1 }
            if status < 0xF0 { running = status }
            else if status < 0xF8 { running = nil }
            if status == 0xF0 || status == 0xF7 {
                // Skip SysEx segments while keeping following short commands aligned.
                while index < end && packet[index] < 0x80 { index += 1 }
                if index < end && [0xF0, 0xF7, 0xF4].contains(packet[index]) { index += 1 }
                deltaNeeded = true
                continue
            }
            guard let width = Self.messageLength(status), index + width - 1 <= end else { return }
            var word = (status < 0xF0 ? UInt32(2) : UInt32(1)) << 28 | UInt32(status) << 16
            if width > 1 {
                for shift in stride(from: 8, through: 8 * (3 - width), by: -8) {
                    guard packet[index] < 128 else { return }
                    word |= UInt32(packet[index]) << shift
                    index += 1
                }
            }
            let scheduled = base + delta
            if current.clockOffset != nil {
                routerRecordNetworkArrival(meterSlot, Int64(-Double(scheduled) * ticksPerUnit), hostTicks)
            }
            let wait = max(0, min(600_000, scheduled))
            routerNetworkObserved(meterSlot, UInt32(NetworkFirstEvent))
            if status == 0xF8 { routerNetworkObserved(meterSlot, UInt32(NetworkFirstClock)) }
            routerNetworkReceive(source, word, hostTicks + UInt64(Double(wait) * ticksPerUnit))
            deltaNeeded = true
        }
    }

    private static func messageLength(_ status: UInt8) -> Int? {
        switch status {
        case 0x80...0xBF, 0xE0...0xEF, 0xF2: 3
        case 0xC0...0xDF, 0xF1, 0xF3: 2
        case 0xF6, 0xF8...0xFF: 1
        default: nil
        }
    }
}
