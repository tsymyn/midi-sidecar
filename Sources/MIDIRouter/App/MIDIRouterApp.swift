import SwiftUI

@main
struct MIDIRouterApp: App {
    @NSApplicationDelegateAdaptor(RouterAppDelegate.self) private var appDelegate
    @State private var model = RoutingModel()

    var body: some Scene {
        Window("MIDI Sidecar", id: "router") {
            ContentView(model: model)
                .background(CloseConfirmation())
                .frame(minWidth: 810, minHeight: 480)
        }
        .defaultSize(width: 1120, height: 680)
    }
}
