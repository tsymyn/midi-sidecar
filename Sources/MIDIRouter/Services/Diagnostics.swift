import Darwin
import Foundation
import Network

@MainActor @Observable
final class Diagnostics {
    private(set) var enabled = false
    private(set) var status = ""
    private var listener: NWListener?
    private var socketPath: String?
    private var clients: [UUID: NWConnection] = [:]
    private var history: [[String: String]] = []
    private var previousStatus = ""
    private let started = ProcessInfo.processInfo.systemUptime

    func record(_ status: String) {
        guard status != previousStatus else { return }
        previousStatus = status
        history.append(["at": Date.now.ISO8601Format(), "status": status])
        if history.count > 50 { history.removeFirst() }
    }

    func start(model: RoutingModel, folder: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".midi-sidecar")) {
        guard listener == nil else { return }
        let socket = folder.appendingPathComponent("diagnostics-\(getpid()).sock")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
            // Validate the existing directory before using it.
        } catch {
            status = error.localizedDescription
            return
        }
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            status = "Diagnostics directory must be owned by this account and private."
            return
        }
        var previous = stat()
        if lstat(socket.path, &previous) == 0 {
            guard previous.st_mode & S_IFMT == S_IFSOCK, previous.st_uid == geteuid(),
                  unlink(socket.path) == 0 else {
                status = "Could not prepare the diagnostics socket."
                return
            }
        }
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .unix(path: socket.path)
            let listener = try NWListener(using: parameters)
            self.listener = listener
            socketPath = socket.path
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                MainActor.assumeIsolated {
                    guard let self, self.listener === listener else { return }
                    switch state {
                    case .ready: self.enabled = true; self.status = "Ready for SSH diagnostics"
                    case .failed(let error): self.stop(); self.status = error.localizedDescription
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self, weak model] connection in
                MainActor.assumeIsolated {
                    guard let self, let model else { connection.cancel(); return }
                    self.accept(connection, model: model)
                }
            }
            listener.start(queue: .main)
        } catch {
            status = error.localizedDescription
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        if let socketPath {
            var info = stat()
            if lstat(socketPath, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK && info.st_uid == geteuid() {
                _ = unlink(socketPath)
            }
        }
        socketPath = nil
        for connection in clients.values { connection.cancel() }
        clients.removeAll()
        enabled = false
        status = ""
    }

    private func accept(_ connection: NWConnection, model: RoutingModel) {
        guard clients.count < 8 else { connection.cancel(); return }
        let id = UUID()
        clients[id] = connection
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.clients.removeValue(forKey: id)?.cancel()
        }
        read(id, buffer: Data(), model: model)
    }

    private func read(_ id: UUID, buffer: Data, model: RoutingModel) {
        guard let connection = clients[id] else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096 - buffer.count) { [weak self, weak model] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self, let model, self.clients[id] != nil else { return }
                let request = buffer + (data ?? Data())
                if request.range(of: Data("\r\n\r\n".utf8)) != nil {
                    let line = String(decoding: request, as: UTF8.self).components(separatedBy: "\r\n")[0]
                    let allowed = line == "GET /v1/diagnostics HTTP/1.1" || line == "GET /v1/diagnostics HTTP/1.0"
                    let body = allowed ? self.snapshot(model) : Data("{}".utf8)
                    let response = "HTTP/1.1 \(allowed ? "200 OK" : "404 Not Found")\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                    connection.send(content: Data(response.utf8) + body, completion: .contentProcessed { _ in
                        MainActor.assumeIsolated { self.clients.removeValue(forKey: id)?.cancel() }
                    })
                } else if done || error != nil || request.count >= 4096 {
                    self.clients.removeValue(forKey: id)?.cancel()
                } else {
                    self.read(id, buffer: request, model: model)
                }
            }
        }
    }

    func snapshot(_ model: RoutingModel) -> Data {
        let ports: [[String: Any]] = model.graph.nodes.map { node in
            let meter = model.activity[node.endpoint]
            let channels = meter?.channels ?? 0
            return [
                "id": node.id.uuidString, "name": node.name, "device": node.deviceName ?? node.name,
                "direction": node.input ? "source" : "destination", "kind": node.kind.rawValue,
                "online": model.isOnline(node), "batchesReceived": model.received[node.endpoint, default: 0],
                "channels": (0..<16).filter { channels & (1 << $0) != 0 }.map { $0 + 1 },
                "clockRecent": DeviceActivity.recent(meter?.clock ?? 0, now: model.now),
                "ccRecent": DeviceActivity.recent(meter?.cc ?? 0, now: model.now),
                "lastLatencyMs": meter?.latency.map { $0 as Any } ?? NSNull(),
                "averageLatencyMs": model.timings[node.endpoint]?.average.map { $0 as Any } ?? NSNull()
            ]
        }
        let routes: [[String: Any]] = model.graph.links.map {
            ["source": $0.source.uuidString, "destination": $0.destination.uuidString,
             "transpose": $0.transpose, "channel": $0.channel, "filterFlags": $0.flags,
             "peer": $0.peerID.map { $0 as Any } ?? NSNull()]
        }
        let peers: [[String: Any]] = model.network.discovered.map {
            ["id": $0.id, "name": $0.label, "available": $0.available, "intermittent": $0.unstable,
             "discoveryInterfaces": $0.interfaces, "sessionStatus": model.network.peerSessions[$0.id]?.status ?? "Not connected",
             "delivery": model.network.deliverySnapshot(peerID: $0.id).map { $0 as Any } ?? NSNull(),
             "startup": model.network.startupSnapshot(peerID: $0.id).map { $0 as Any } ?? NSNull()]
        }
        let snapshot: [String: Any] = [
            "schema": 1, "app": "MIDI Sidecar", "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "development",
            "at": Date.now.ISO8601Format(), "uptimeSeconds": ProcessInfo.processInfo.systemUptime - started,
            "coreMIDIStatus": model.status, "sendErrors": model.errors, "networkStatus": model.network.status,
            "networkActive": model.network.active, "udpSent": model.networkPacketsSent,
            "listenerDelivery": model.network.deliverySnapshot().map { $0 as Any } ?? NSNull(),
            "listenerStartup": model.network.startupSnapshot().map { $0 as Any } ?? NSNull(), "ports": ports,
            "routes": routes, "peers": peers, "recentNetworkStatus": history
        ]
        return (try? JSONSerialization.data(withJSONObject: snapshot, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
    }
}
