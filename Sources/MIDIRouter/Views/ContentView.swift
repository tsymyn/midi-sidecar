import SwiftUI
import UniformTypeIdentifiers

private struct DiagnosticsDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    var bytes: Data

    init(bytes: Data) { self.bytes = bytes }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.bytes = bytes
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: bytes)
    }
}

struct ContentView: View {
    var model: RoutingModel
    @Environment(\.undoManager) private var undo
    @State private var selectedLink: UUID?
    @State private var showingNetwork = false
    @State private var showingDiagnostics = false
    @State private var exportingDiagnostics = false
    @State private var diagnosticsDocument: DiagnosticsDocument?
    @State private var diagnosticsFilename = "MIDI-Sidecar-Diagnostics"
    @State private var exportError = ""
    @State private var dismissedErrors: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Routing").font(.headline)
                Button("RTP-MIDI", systemImage: "network") { showingNetwork.toggle() }
                    .popover(isPresented: $showingNetwork, arrowEdge: .bottom) {
                        networkControls.padding(14).frame(width: 300)
                    }
                Button("Diagnostics", systemImage: "stethoscope") { showingDiagnostics.toggle() }
                    .popover(isPresented: $showingDiagnostics, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Diagnostics").font(.headline)
                            Button("Save Diagnostics…") {
                                diagnosticsDocument = DiagnosticsDocument(bytes: model.diagnostics.snapshot(model))
                                let stamp = Date.now.ISO8601Format().replacingOccurrences(of: ":", with: "-")
                                diagnosticsFilename = "MIDI-Sidecar-Diagnostics-\(stamp)"
                                showingDiagnostics = false
                                exportingDiagnostics = true
                            }
                            Text("Save a snapshot locally or to a shared Drive folder.")
                                .font(.caption).foregroundStyle(.secondary)
                            Divider()
                            Text("Remote Access").font(.subheadline.weight(.semibold))
                            Text("Read-only access through SSH using this Mac account.")
                                .font(.caption).foregroundStyle(.secondary)
                            if model.diagnostics.enabled {
                                Button("Disable Diagnostics") { model.diagnostics.stop() }
                            } else {
                                Button("Enable Diagnostics") { model.diagnostics.start(model: model) }
                            }
                            if !model.diagnostics.status.isEmpty { Text(model.diagnostics.status).font(.caption) }
                        }.padding(14).frame(width: 285)
                    }
                Spacer(minLength: 8)
                HStack(spacing: 10) {
                    key("Physical", color: EndpointKind.physical.tint)
                    key("Virtual", color: EndpointKind.virtual.tint)
                    key("Network port", color: EndpointKind.network.tint)
                    key("Bonjour peer", color: .cyan)
                }
                .font(.caption)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Device colors")
                Spacer()
                if !model.status.isEmpty { Text(model.status).foregroundStyle(.orange) }
                if model.network.active {
                    Text(model.network.status).lineLimit(1).foregroundStyle(.secondary)
                }
                Text("\(model.graph.links.count) connections").foregroundStyle(.secondary)
            }
            .padding(12)
            Divider()
            RoutingCanvas(model: model, selectedLink: $selectedLink)
                .overlay(alignment: .top) {
                    VStack(spacing: 8) {
                        ForEach(currentErrors.filter { !dismissedErrors.contains($0) }, id: \.self) { error in
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                Text(error).fixedSize(horizontal: false, vertical: true)
                                Button {
                                    dismissedErrors.insert(error)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Dismiss error")
                            }
                            .padding(.horizontal, 15).padding(.vertical, 11)
                            .foregroundStyle(.white)
                            .background(Color(white: 0.15), in: RoundedRectangle(cornerRadius: 15))
                            .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(.orange.opacity(0.55)) }
                        }
                    }
                    .frame(maxWidth: 540)
                    .padding(16)
                }
                .onChange(of: currentErrors) { _, errors in
                    dismissedErrors.formIntersection(errors)
                }
            if let link = model.graph.links.first(where: { $0.id == selectedLink }) {
                Divider()
                inspector(link).padding(12)
            }
        }
        .fileExporter(isPresented: $exportingDiagnostics, document: diagnosticsDocument,
                      contentType: .json, defaultFilename: diagnosticsFilename) { result in
            switch result {
            case .success: exportError = ""
            case .failure(let error): exportError = "Could not save diagnostics. " + error.localizedDescription
            }
        }
    }

    private var currentErrors: [String] {
        [model.status, model.network.errorNotice, exportError,
         model.errors > 0 ? "\(model.errors) Core MIDI send errors" : ""]
            .filter { !$0.isEmpty } + model.network.deliveryNotices.sorted(by: { $0.key < $1.key }).map(\.value)
    }

    private func key(_ label: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label).foregroundStyle(.secondary)
        }
    }

    private var networkControls: some View {
        @Bindable var network = model.network
        return VStack(alignment: .leading, spacing: 6) {
            Text("RTP-MIDI Listener").font(.subheadline.weight(.semibold))
            Text("MIDI Router In lets local apps send into the canvas. The RTP-MIDI listener exposes a separate port for apps that send directly to the network.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if network.active {
                Text(network.name).foregroundStyle(.orange)
                Text(network.status).font(.caption).foregroundStyle(.secondary)
                if let destination = model.endpoints.first(where: { $0.ref == network.destination }) {
                    Label("\(model.received[destination.id, default: 0]) MIDI received · \(model.networkPacketsSent) UDP sent",
                          systemImage: model.active.contains(destination.id) ? "circle.fill" : "circle")
                    .font(.caption.monospacedDigit())
                    .help("Local MIDI batches received by this port, and RTP-MIDI datagrams handed to UDP")
                }
                HStack {
                    Button("Restart") { network.restart() }
                    Button("Stop") { model.stopNetwork() }
                }
                .controlSize(.small)
            } else {
                TextField("Session name", text: $network.name)
                Button("Start Network Session") { model.startNetwork() }
                if !network.status.isEmpty {
                    Text(network.status).font(.caption).foregroundStyle(.orange)
                }
            }
            Divider()
        }
    }

    private func inspector(_ link: Link) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Connection").font(.headline)
                Spacer()
                Button("Delete", role: .destructive) {
                    model.removeLink(link.id, undo: undo)
                    selectedLink = nil
                }
            }
            HStack {
                Stepper("Transpose \(link.transpose) st", value: binding(\.transpose, on: link), in: -48...48)
                Picker("Output channel", selection: binding(\.channel, on: link)) {
                    Text("Preserve").tag(0)
                    ForEach(1...16, id: \.self) { Text("\($0)").tag($0) }
                }
            }
            HStack {
                Toggle("Drop timing", isOn: flag(1, on: link))
                Toggle("Drop CC", isOn: flag(2, on: link)).disabled(link.flags & 4 != 0)
                Toggle("CC only", isOn: flag(4, on: link)).disabled(link.flags & 2 != 0)
            }
        }
    }

    private func binding(_ key: WritableKeyPath<Link, Int>, on link: Link) -> Binding<Int> {
        Binding(get: { link[keyPath: key] }, set: { value in
            var next = link
            next[keyPath: key] = value
            model.update(next, undo: undo)
        })
    }

    private func flag(_ bit: Int, on link: Link) -> Binding<Bool> {
        Binding(get: { link.flags & bit != 0 }, set: { enabled in
            var next = link
            next.flags = enabled ? link.flags | bit : link.flags & ~bit
            model.update(next, undo: undo)
        })
    }
}
