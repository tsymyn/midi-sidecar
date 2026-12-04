import SwiftUI

struct RoutingCanvas: View {
    var model: RoutingModel
    @Binding var selectedLink: UUID?
    @Environment(\.undoManager) private var undo
    @State private var origin: CGPoint = .zero
    @State private var zoom: CGFloat = 1
    @State private var movingPeer: String?
    @GestureState private var peerDrag: CGSize = .zero
    @State private var moving: String?
    @State private var movement: CGSize = .zero
    @State private var cable: Cable?

    @State private var showingReset = false
    @State private var addingVirtual = false
    @State private var virtualName = ""
    @State private var virtualError = ""
    @State private var removingVirtual: DeviceCard?

    private struct PeerCard: Identifiable {
        var peer: NetworkSessions.Discovered
        var rect: CGRect
        var id: String { peer.id }
    }

    private var peers: [PeerCard] {
        let edge = max(544, devices.map { $0.rect.maxX }.max() ?? 0)
        let x = ((edge + 60) / DeviceCard.grid).rounded(.up) * DeviceCard.grid
        return model.canvasPeers.enumerated().map { index, peer in
            let initial = CGPoint(x: x + 125, y: 120 + CGFloat(index) * 168)
            let position = model.peerPositions[peer.id] ?? initial
            return PeerCard(peer: peer, rect: CGRect(x: position.x - 125, y: position.y - 68,
                                                     width: 250, height: 136))
        }
    }

    private var devices: [DeviceCard] {
        model.cards.filter { NetworkSessions.peerID($0.id) == nil }
    }

    private struct Cable {
        var anchor: CGPoint
        var isSource: Bool
        var end: CGPoint
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                grid
                    .contentShape(Rectangle())
                    .onTapGesture { selectedLink = nil }
                    .contextMenu {
                        Button("Add Virtual Device…") {
                            virtualName = ""
                            virtualError = ""
                            addingVirtual = true
                        }
                        if !model.hiddenVirtualDevices.isEmpty {
                            Button("Show Hidden Virtual Devices") { model.showHiddenVirtualDevices() }
                        }
                        Button("Disconnect All") {
                            model.disconnectAll(undo: undo)
                            selectedLink = nil
                        }
                        .disabled(model.graph.links.isEmpty)
                        Divider()
                        Button("Clean Up") { cleanUp(byName: false, viewport: proxy.size) }
                        Button("Clean Up by Name") { cleanUp(byName: true, viewport: proxy.size) }
                        Divider()
                        Button("Reset Canvas…", role: .destructive) { showingReset = true }
                    }
                ForEach(model.graph.links) { link in
                    if let source = model.graph.nodes.first(where: { $0.id == link.source }),
                       let destination = model.graph.nodes.first(where: { $0.id == link.destination }) {
                        linkView(link, source: source, destination: destination)
                    }
                }
                if let cable {
                    wire(cable.isSource ? cable.anchor : cable.end, cable.isSource ? cable.end : cable.anchor)
                        .stroke(.tint, style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
                        .allowsHitTesting(false)
                }
                ForEach(devices) { device in
                    deviceView(device)
                }
                ForEach(peers) { peer in
                    peerView(peer)
                }
                if devices.isEmpty && peers.isEmpty {
                    ContentUnavailableView("No MIDI devices", systemImage: "point.3.connected.trianglepath.dotted",
                                           description: Text("Discovered ports and sessions appear here."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                }
                VStack(alignment: .trailing, spacing: 6) {
                    minimap(proxy.size)
                    HStack(spacing: 6) {
                        Button { changeZoom(by: 1 / 1.2, at: CGPoint(x: proxy.size.width / 2, y: proxy.size.height / 2)) } label: { Image(systemName: "minus") }
                            .help("Zoom out")
                        Text("\(Int(zoom * 100))%").monospacedDigit().font(.caption)
                        Button { changeZoom(by: 1.2, at: CGPoint(x: proxy.size.width / 2, y: proxy.size.height / 2)) } label: { Image(systemName: "plus") }
                            .help("Zoom in")
                        Button { fit(proxy.size) } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                            .keyboardShortcut("z", modifiers: .shift)
                            .help("Zoom to all (Shift-Z)").accessibilityLabel("Zoom to all")
                    }.buttonStyle(.borderless)
                }
                .padding(8)
                .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 8))
                .environment(\.colorScheme, .dark)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(12)
            }
            .background {
                CanvasNavigation(pan: { displacement in
                    origin.x += displacement.width
                    origin.y += displacement.height
                }, magnify: { factor, anchor in
                    changeZoom(by: factor, at: anchor)
                })
            }
            .coordinateSpace(name: "canvas")
            .clipped()
            .onAppear { if !peers.isEmpty { fit(proxy.size) } }
            .onChange(of: peers.isEmpty) { _, isEmpty in
                if !isEmpty && origin == .zero && zoom == 1 { fit(proxy.size) }
            }
            .sheet(isPresented: $addingVirtual) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Add Virtual Device").font(.headline)
                    TextField("Device name", text: $virtualName)
                    if !virtualError.isEmpty { Text(virtualError).font(.caption).foregroundStyle(.red) }
                    HStack {
                        Spacer()
                        Button("Cancel") { addingVirtual = false }.keyboardShortcut(.cancelAction)
                        Button("Add") {
                            if let error = model.createVirtualDevice(named: virtualName) {
                                virtualError = error
                            } else {
                                addingVirtual = false
                                fit(proxy.size)
                            }
                        }
                        .keyboardShortcut(.defaultAction)
                        .disabled(virtualName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(20)
                .frame(width: 330)
            }
            .alert("Remove virtual device?", isPresented: Binding(
                get: { removingVirtual != nil }, set: { if !$0 { removingVirtual = nil } }
            ), presenting: removingVirtual) { card in
                Button("Cancel", role: .cancel) {}
                Button("Remove", role: .destructive) {
                    model.removeVirtualDevice(card)
                    selectedLink = nil
                }
            } message: { card in
                Text(card.id.hasPrefix("router-virtual-")
                     ? "\(card.name) and its cables will be removed, and its MIDI ports will close."
                     : "\(card.name) and its cables will be removed from the canvas. You can show the device again from the canvas menu.")
            }
            .alert("Reset the routing canvas?", isPresented: $showingReset) {
                Button("Cancel", role: .cancel) {}
                Button("Reset Canvas", role: .destructive) {
                    model.cleanUp(byName: true, reset: true, undo: undo)
                    selectedLink = nil
                    fit(proxy.size)
                }
            } message: {
                Text("This removes all routing connections and rearranges the discovered devices.")
            }
        }
    }

    private var grid: some View {
        Canvas { context, size in
            let step = DeviceCard.grid * zoom
            let opacity = 0.30 * min(1, pow(zoom, 1.5))
            let diameter = min(1.6, max(0.65, 1.6 * zoom))
            var dots = Path()
            for x in stride(from: origin.x.truncatingRemainder(dividingBy: step),
                            to: size.width, by: step) {
                for y in stride(from: origin.y.truncatingRemainder(dividingBy: step),
                                to: size.height, by: step) {
                    dots.addEllipse(in: CGRect(x: x, y: y, width: diameter, height: diameter))
                }
            }
            context.fill(dots, with: .color(.white.opacity(opacity)))
        }
        .background(Color(red: 7 / 255.0, green: 7 / 255.0, blue: 6 / 255.0))
    }

    private func screen(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x * zoom + origin.x,
                y: point.y * zoom + origin.y)
    }

    private func center(_ device: DeviceCard) -> CGPoint {
        let offset = moving == device.id ? movement : .zero
        let point = screen(device.position)
        return CGPoint(x: point.x + offset.width, y: point.y + offset.height)
    }

    private func portY(_ index: Int, in device: DeviceCard) -> CGFloat {
        -device.height / 2 + 97 + CGFloat(index) * 24
    }

    private func handle(_ node: Node) -> CGPoint {
        if let key = node.deviceKey, let id = NetworkSessions.peerID(key),
           let item = peers.first(where: { $0.id == id }) {
            return handle(item, source: node.input)
        }
        guard let device = devices.first(where: { $0.ports.contains(where: { $0.id == node.id }) }) else {
            return screen(node.position)
        }
        let ports = node.input ? device.outputs : device.inputs
        let index = ports.firstIndex(where: { $0.id == node.id }) ?? 0
        let point = center(device)
        return CGPoint(x: point.x + (node.input ? 1 : -1) * DeviceCard.width * zoom / 2,
                       y: point.y + portY(index, in: device) * zoom)
    }

    private func controls(_ a: CGPoint, _ b: CGPoint) -> (CGPoint, CGPoint) {
        let bend = max(34, abs(b.x - a.x) * 0.45)
        return (CGPoint(x: a.x + bend, y: a.y), CGPoint(x: b.x - bend, y: b.y))
    }

    private func wire(_ a: CGPoint, _ b: CGPoint) -> Path {
        let (first, second) = controls(a, b)
        return Path { path in
            path.move(to: a)
            path.addCurve(to: b, control1: first, control2: second)
        }
    }

    private func point(_ t: CGFloat, from a: CGPoint, to b: CGPoint) -> CGPoint {
        let (first, second) = controls(a, b)
        let s = 1 - t
        let weights = [s*s*s, 3*t*s*s, 3*t*t*s, t*t*t]
        return CGPoint(x: zip([a.x, first.x, second.x, b.x], weights).reduce(0) { $0 + $1.0 * $1.1 },
                       y: zip([a.y, first.y, second.y, b.y], weights).reduce(0) { $0 + $1.0 * $1.1 })
    }

    private func linkView(_ link: Link, source: Node, destination: Node) -> some View {
        let a = handle(source), b = handle(destination)
        let path = wire(a, b)
        let selected = selectedLink == link.id
        return ZStack {
            if model.activeCables.contains(link.id) {
                path.stroke(source.kind.tint.opacity(0.13), lineWidth: 12).allowsHitTesting(false)
                path.stroke(source.kind.tint.opacity(0.30), lineWidth: 7).allowsHitTesting(false)
            }
            path.stroke(selected ? Color.accentColor : source.kind.tint.opacity(0.75), lineWidth: selected ? 3 : 2)
            if let pulses = model.cablePulses[link.id], !pulses.isEmpty {
                cableActivity(pulses, from: a, to: b, tint: source.kind.tint)
            }
            path.strokedPath(StrokeStyle(lineWidth: 14))
                .fill(.clear)
                .contentShape(path.strokedPath(StrokeStyle(lineWidth: 14)))
                .onTapGesture(count: 2) { model.removeLink(link.id, undo: undo) }
                .onTapGesture { selectedLink = link.id }
            grip(at: point(0.22, from: a, to: b), tint: source.kind.tint, radius: 4)
                .gesture(connect(from: destination, replacing: link.id))
                .help("Move source end")
            grip(at: point(0.78, from: a, to: b), tint: destination.kind.tint, radius: 4)
                .gesture(connect(from: source, replacing: link.id))
                .help("Move destination end")
        }
    }

    private func cableActivity(_ pulses: [Date], from a: CGPoint, to b: CGPoint, tint: Color) -> some View {
        let points = (0...24).map { point(CGFloat($0) / 24, from: a, to: b) }
        let distances = zip(points, points.dropFirst()).reduce(into: [CGFloat.zero]) { cumulative, segment in
            cumulative.append(cumulative.last! + hypot(segment.1.x - segment.0.x, segment.1.y - segment.0.y))
        }
        let length = distances.last ?? 0
        let travelTime = max(0.06, TimeInterval(length / (zoom * 15 * DeviceCard.grid)) * (0.7 / 1.35))
        let active = pulses.last.map { model.cableAnimationTime.timeIntervalSince($0) < travelTime } ?? false
        return TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !active)) { frame in
            Canvas { context, _ in
                guard active else { return }
                let traveling = pulses.map { frame.date.timeIntervalSince($0) }
                    .filter { $0 >= 0 && $0 < travelTime }
                for age in traveling {
                    let distance = CGFloat(age / travelTime) * length
                    guard let end = distances.firstIndex(where: { $0 > distance }) else { continue }
                    let start = end - 1
                    let fraction = (distance - distances[start]) / (distances[end] - distances[start])
                    let x = points[start].x + (points[end].x - points[start].x) * fraction
                    let y = points[start].y + (points[end].y - points[start].y) * fraction
                    context.fill(Path(ellipseIn: CGRect(x: x - 6, y: y - 6, width: 12, height: 12)),
                                 with: .color(tint.opacity(0.24)))
                    context.fill(Path(ellipseIn: CGRect(x: x - 2.5, y: y - 2.5, width: 5, height: 5)),
                                 with: .color(tint))
                }
            }
        }
        .allowsHitTesting(false)
    }

    private struct ArrowHandle: Shape {
        func path(in rect: CGRect) -> Path {
            Path {
                $0.move(to: CGPoint(x: rect.minX, y: rect.minY))
                $0.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
                $0.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
                $0.closeSubpath()
            }
        }
    }

    private func grip(at position: CGPoint, tint: Color, radius: CGFloat, arrow: Bool = false) -> some View {
        Group {
            if arrow { ArrowHandle().fill(tint) } else { Circle().fill(tint) }
        }
        .frame(width: radius * 2, height: radius * 2)
        .frame(width: 22, height: 22).contentShape(Rectangle()).position(position)
    }

    private func closeTo(_ a: CGPoint, _ b: CGPoint) -> Bool {
        hypot(a.x - b.x, a.y - b.y) < 18
    }

    private func handle(_ peer: PeerCard, source: Bool) -> CGPoint {
        peerPoint(CGPoint(x: source ? peer.rect.maxX : peer.rect.minX, y: peer.rect.minY + 98), for: peer)
    }

    private func peerPoint(_ point: CGPoint, for peer: PeerCard) -> CGPoint {
        let translated = screen(point)
        let displacement = movingPeer == peer.id ? peerDrag : .zero
        return CGPoint(x: translated.x + displacement.width, y: translated.y + displacement.height)
    }

    private func hitNode(at point: CGPoint, source: Bool) -> Node? {
        devices.flatMap(\.ports).last { $0.input == source && closeTo(handle($0), point) }
    }

    private func connect(from node: Node, replacing id: UUID? = nil) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named("canvas"))
            .onChanged { value in cable = Cable(anchor: handle(node), isSource: node.input, end: value.location) }
            .onEnded { value in
                defer { cable = nil }
                if let peer = peers.first(where: { closeTo(handle($0, source: !node.input), value.location) }),
                   let port = model.networkPort(input: !node.input, for: peer.peer) {
                    model.link(node.id, port.id, replacing: id, peerID: peer.id, undo: undo)
                } else if let target = hitNode(at: value.location, source: !node.input) {
                    model.link(node.id, target.id, replacing: id, undo: undo)
                }
            }
    }

    private func connect(from item: PeerCard, source: Bool) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named("canvas"))
            .onChanged { value in
                cable = Cable(anchor: handle(item, source: source), isSource: source, end: value.location)
            }
            .onEnded { value in
                defer { cable = nil }
                let target: Node?
                if let peer = peers.first(where: { $0.id != item.id && closeTo(handle($0, source: !source), value.location) }) {
                    target = model.networkPort(input: !source, for: peer.peer)
                } else {
                    target = hitNode(at: value.location, source: !source)
                }
                guard let target, let port = model.networkPort(input: source, for: item.peer) else { return }
                model.link(port.id, target.id, peerID: item.id, undo: undo)
            }
    }

    private func deviceView(_ device: DeviceCard) -> some View {
        let tint = device.kind.tint
        let times = device.outputs.compactMap { model.timings[$0.endpoint] }
        let averages = times.compactMap(\.average)
        let average = averages.isEmpty ? nil : averages.reduce(0, +) / Double(averages.count)
        let meters = device.ports.compactMap { model.activity[$0.endpoint] }
        let offline = device.ports.allSatisfy { !model.isOnline($0) }
        let unstable = device.ports.contains { model.unstablePorts.contains($0.endpoint) }
        let series = model.timingGraphs["device:" + device.id] ?? []
        return ZStack {
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: 9).fill(Color(white: 0.095).opacity(0.88))
                timingGraph(series, tint: tint).clipShape(RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(device.name).lineLimit(1).foregroundStyle(tint)
                            .font(.system(size: 15, weight: .semibold)).help(device.name)
                        if unstable {
                            Image(systemName: "exclamationmark.triangle").foregroundStyle(.yellow)
                                .help("This device disappeared and returned within ten seconds.")
                        }
                    }
                    HStack {
                        if offline {
                            Text("Offline")
                        } else {
                            Text(device.id == "router-rtp" ? "Direct RTP-MIDI port" :
                                 device.id == "router-app-input" ? "App output → canvas" : device.kind.rawValue.capitalized)
                        }
                        Spacer()
                        if let average {
                            Text(microseconds(average) + " avg")
                                .monospacedDigit().help("Local forwarding time averaged across active outputs")
                        }
                    }.foregroundStyle(.secondary).font(.caption)
                    meterRow(meters)
                    channelRow(meters)
                }
                .padding(.horizontal, 12)
                .padding(.top, 9)
                ForEach(Array(device.inputs.enumerated()), id: \.element.id) { index, port in
                    portLabel(port, width: DeviceCard.width / 2 - 16)
                        .position(x: DeviceCard.width / 4 + 5, y: device.height / 2 + portY(index, in: device))
                }
                ForEach(Array(device.outputs.enumerated()), id: \.element.id) { index, port in
                    portLabel(port, width: DeviceCard.width / 2 - 16)
                        .position(x: DeviceCard.width * 3 / 4 - 5, y: device.height / 2 + portY(index, in: device))
                }
            }
            .frame(width: DeviceCard.width, height: device.height)
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(tint.opacity(0.8)) }
            .foregroundStyle(.white)
            .environment(\.colorScheme, .dark)
            .scaleEffect(zoom)
            .opacity(offline ? 0.46 : 1)
            .position(center(device))
            .contextMenu {
                if device.kind == .virtual {
                    Button("Remove…", role: .destructive) { removingVirtual = device }
                }
            }
            .gesture(DragGesture(coordinateSpace: .named("canvas"))
                .onChanged { value in moving = device.id; movement = value.translation }
                .onEnded { value in
                    model.move(device, to: CGPoint(x: device.position.x + value.translation.width / zoom,
                                                    y: device.position.y + value.translation.height / zoom), undo: undo)
                    moving = nil
                    movement = .zero
                })
            ForEach(device.ports) { port in
                grip(at: handle(port), tint: model.active.contains(port.endpoint) ? .green : tint,
                     radius: model.active.contains(port.endpoint) ? 7 : 5, arrow: true)
                    .opacity(model.isOnline(port) ? 1 : 0.46)
                    .gesture(connect(from: port))
                    .help(portDescription(port))
                    .accessibilityLabel(portDescription(port))
            }
        }
    }

    private func portDescription(_ port: Node) -> String {
        let direction = port.input ? "Out" : "In"
        return "\(direction) · \(port.portName ?? port.name)"
    }

    private func portLabel(_ port: Node, width: CGFloat) -> some View {
        let count = model.received[port.endpoint, default: 0]
        let label = portDescription(port)
        return Text(label)
            .font(.caption2)
            .lineLimit(1)
            .foregroundStyle(model.isOnline(port) ? Color.white.opacity(0.84) : .secondary)
            .frame(width: width, alignment: port.input ? .trailing : .leading)
            .help(count == 0 ? label : "\(label) · \(count.formatted()) MIDI batches received")
    }

    private func microseconds(_ milliseconds: Double?) -> String {
        guard let milliseconds else { return "— µs" }
        return (milliseconds * 1000).formatted(.number.precision(.fractionLength(0))) + " µs"
    }

    private func meterRow(_ meters: [DeviceActivity], networkInbound: DeviceActivity? = nil, peer: Bool = false) -> some View {
        let recent = meters.filter { DeviceActivity.recent($0.last, now: model.now) }
        let clock = meters.contains { DeviceActivity.recent($0.clock, now: model.now) }
        let cc = meters.contains { DeviceActivity.recent($0.cc, now: model.now) }
        let latency = meters.filter { $0.latency != nil }.max(by: { $0.last < $1.last })?.latency
        let jitter = peer ? networkInbound?.jitter : meters.filter { $0.jitter != nil }
            .max(by: { $0.last < $1.last })?.jitter
        return HStack(spacing: 6) {
            Image(systemName: recent.isEmpty ? "circle" : "circle.fill")
                .foregroundStyle(recent.isEmpty ? Color.secondary : .green)
                .help(recent.isEmpty ? "No MIDI seen in the last five minutes" : "MIDI seen in the last five minutes")
            Text("CLK").foregroundStyle(clock ? Color.cyan : .secondary)
                .help("Timing Clock seen in the last five minutes")
            Text("CC").foregroundStyle(cc ? Color.yellow : .secondary)
                .help("Control Change seen in the last five minutes")
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 2) {
                Text("Jitter " + microseconds(jitter))
                    .help("Smoothed absolute change in timing offset between events")
                Text("Local " + microseconds(latency))
                    .help("Most recent local forwarding time")
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .font(.system(size: 9, weight: .medium, design: .monospaced))
        .foregroundStyle(.secondary)
    }

    private func channelRow(_ meters: [DeviceActivity]) -> some View {
        let channels = meters.filter { DeviceActivity.recent($0.last, now: model.now) }
            .reduce(UInt16.zero) { $0 | $1.channels }
        return HStack(spacing: 0) {
            Text("Ch").fixedSize().padding(.trailing, 5)
            ForEach(1...16, id: \.self) { channel in
                let active = (channels & (1 << (channel - 1))) != 0
                Text(channel, format: .number)
                    .fixedSize()
                    .frame(maxWidth: .infinity)
                    .foregroundStyle(active ? Color.green : Color.white.opacity(0.38))
                    .accessibilityLabel("Channel \(channel), \(active ? "active in the last five minutes" : "idle")")
            }
        }
        .font(.system(size: 9, weight: .medium, design: .monospaced))
        .foregroundStyle(.secondary)
    }

    private func peerView(_ item: PeerCard) -> some View {
        let wired = model.isPeerWired(item.id)
        let connected = item.peer.available && model.network.peerSessions[item.id]?.connected == true
        let ports = wired ? model.graph.nodes.filter { $0.deviceKey == NetworkSessions.peerKey(item.id) } : []
        let live = connected && ports.contains { model.active.contains($0.endpoint) }
        let meters = connected ? model.peerActivity[item.id] ?? [:] : [:]
        let session = model.network.peerSessions[item.id]
        let waiting = connected && !model.network.peersWithTraffic.contains(item.id)
        let status = connected ? (waiting ? "Waiting for MIDI" : "Connected") :
            !item.peer.available ? "Offline" : session?.status == "Reconnecting" ? "Reconnecting" :
            wired ? "Connecting" : "Discovered"
        return ZStack {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(item.peer.label).font(.system(size: 15, weight: .semibold)).foregroundStyle(.cyan)
                        .lineLimit(1).help(item.peer.label)
                    Spacer(minLength: 0)
                    if item.peer.unstable {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.yellow)
                            .help("Intermittently discoverable. The Bonjour advertisement disappeared and returned within ten seconds.")
                    }
                }
                HStack {
                    Text(status)
                        .foregroundStyle(waiting ? Color.yellow : connected ? Color.green : .secondary)
                        .help(waiting ? "RTP-MIDI handshake complete. Sidecar has not seen MIDI from this session." :
                              session?.status ?? status)
                    Spacer()
                    meterRow(Array(meters.values), networkInbound: meters[true], peer: true)
                }.font(.caption2)
                channelRow(Array(meters.values))
                HStack {
                    Text("In")
                    Spacer()
                    Text("Out")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                let networkLabel = item.peer.isLocal ? "This Mac" : item.peer.interfaces.joined(separator: " · ")
                Text(networkLabel.isEmpty ? " " : networkLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(networkLabel)
            }
            .padding(12)
            .frame(width: item.rect.width, height: item.rect.height, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 9).fill(Color(red: 0.055, green: 0.115, blue: 0.18).opacity(0.88))
                timingGraph(model.timingGraphs["peer:" + item.id] ?? [], tint: .cyan)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
            }
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.cyan.opacity(0.65)) }
            .environment(\.colorScheme, .dark)
            .scaleEffect(zoom)
            .opacity(item.peer.available ? 1 : 0.48)
            .position(peerPoint(CGPoint(x: item.rect.midX, y: item.rect.midY), for: item))
            .gesture(DragGesture(coordinateSpace: .named("canvas"))
                .updating($peerDrag) { value, displacement, _ in displacement = value.translation }
                .onChanged { _ in movingPeer = item.id }
                .onEnded { value in
                    model.movePeer(item.id,
                                   to: CGPoint(x: item.rect.midX + value.translation.width / zoom,
                                               y: item.rect.midY + value.translation.height / zoom),
                                   undo: undo)
                    movingPeer = nil
                })
            ForEach([false, true], id: \.self) { source in
                let active = live && ports.contains { $0.input == source && model.active.contains($0.endpoint) }
                grip(at: handle(item, source: source), tint: active ? .green : .cyan, radius: 5, arrow: true)
                    .opacity(item.peer.available ? 1 : 0.48)
                    .gesture(connect(from: item, source: source))
                    .help(source ? "Drag from peer output to a local input" : "Drag between peer input and a local output")
            }
        }
    }

    private func timingGraph(_ samples: [TimingPoint], tint: Color) -> some View {
        Canvas { context, size in
            guard !samples.isEmpty else { return }
            let min = Swift.min(-10, samples.map(\.low).min() ?? 0)
            let max = Swift.max(10, samples.map(\.high).max() ?? 0)
            let lower = (min / 5).rounded(.down) * 5
            let upper = (max / 5).rounded(.up) * 5
            let top: CGFloat = 9
            let plotHeight = Swift.max(1, size.height - 2 * top)
            func y(_ sample: Double) -> CGFloat { top + plotHeight * (upper - sample) / (upper - lower) }
            let zero = y(0)
            let tickWidth = size.width / CGFloat(RoutingModel.timingGraphCapacity - 1)
            var baseline = Path()
            baseline.move(to: CGPoint(x: 0, y: zero))
            baseline.addLine(to: CGPoint(x: size.width, y: zero))
            context.stroke(baseline, with: .color(tint.opacity(0.22)),
                           style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
            var envelope = Path()
            let points = samples.enumerated().map { index, sample in
                let x = CGFloat(index) * tickWidth
                if sample.low < sample.high {
                    envelope.move(to: CGPoint(x: x, y: y(sample.low)))
                    envelope.addLine(to: CGPoint(x: x, y: y(sample.high)))
                }
                return CGPoint(x: x, y: y(sample.value))
            }
            context.stroke(envelope, with: .color(tint.opacity(0.38)), lineWidth: 1)
            var line = Path()
            line.addLines(points)
            context.stroke(line, with: .color(tint.opacity(0.58)), lineWidth: 1.5)
            if let last = points.last {
                context.fill(Path(ellipseIn: CGRect(x: last.x - 2, y: last.y - 2, width: 4, height: 4)),
                             with: .color(tint.opacity(0.8)))
            }
            for (label, position) in [("+\(upper.formatted()) ms", top),
                                      ("0", zero), ("\(lower.formatted()) ms", size.height - top)] {
                context.draw(Text(label).font(.system(size: 8, design: .monospaced))
                    .foregroundColor(tint.opacity(0.45)), at: CGPoint(x: size.width - 5, y: position), anchor: .trailing)
            }
        }
        .allowsHitTesting(false)
        .accessibilityLabel("MIDI timing offset, auto-scaled in milliseconds")
    }

    private var bounds: CGRect {
        (devices.map(\.rect) + peers.map(\.rect)).reduce(CGRect.null) { $0.union($1) }
    }

    private func cleanUp(byName: Bool, viewport: CGSize) {
        model.cleanUp(byName: byName, undo: undo)
        fit(viewport)
    }

    private func minimap(_ viewport: CGSize) -> some View {
        Canvas { context, size in
            let visible = CGRect(x: -origin.x / zoom, y: -origin.y / zoom,
                                 width: viewport.width / zoom, height: viewport.height / zoom)
            let extent = bounds.union(visible).insetBy(dx: -16, dy: -16)
            let scale = min(size.width / extent.width, size.height / extent.height)
            let insetX = (size.width - extent.width * scale) / 2
            let insetY = (size.height - extent.height * scale) / 2
            func map(_ rect: CGRect) -> CGRect {
                CGRect(x: (rect.minX - extent.minX) * scale + insetX,
                       y: (rect.minY - extent.minY) * scale + insetY,
                       width: rect.width * scale, height: rect.height * scale)
            }
            for device in devices {
                context.stroke(Path(map(device.rect)), with: .color(device.kind.tint), lineWidth: 1)
            }
            for peer in peers {
                context.stroke(Path(map(peer.rect)), with: .color(.cyan), lineWidth: 1)
            }
            context.stroke(Path(map(visible)), with: .color(.white.opacity(0.65)), lineWidth: 1)
        }.frame(width: 155, height: 88).accessibilityLabel("Routing canvas overview")
    }

    private func changeZoom(by factor: CGFloat, at anchor: CGPoint) {
        guard factor.isFinite, factor > 0 else { return }
        let scale = min(1.75, max(0.1, zoom * factor))
        let ratio = scale / zoom
        origin = CGPoint(x: anchor.x - (anchor.x - origin.x) * ratio,
                         y: anchor.y - (anchor.y - origin.y) * ratio)
        zoom = scale
    }

    private func fit(_ size: CGSize) {
        guard !bounds.isNull else { return }
        zoom = max(0.1, min(1, (size.width - 50) / bounds.width, (size.height - 60) / bounds.height))
        origin = CGPoint(x: size.width / 2 - bounds.midX * zoom, y: size.height / 2 - bounds.midY * zoom)
    }
}
