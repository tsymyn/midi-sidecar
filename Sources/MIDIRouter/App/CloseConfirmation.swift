import AppKit
import SwiftUI

@MainActor
final class RouterAppDelegate: NSObject, NSApplicationDelegate {
    static weak var routingWindow: NSWindow?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        confirmStop("Quit MIDI Sidecar?") ? .terminateNow : .terminateCancel
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag, let window = Self.routingWindow else { return true }
        window.makeKeyAndOrderFront(nil)
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@MainActor
private func confirmStop(_ title: String) -> Bool {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = "MIDI forwarding and network sessions will stop."
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Stop Routing")
    alert.buttons[1].keyEquivalent = ""
    return alert.runModal() == .alertSecondButtonReturn
}

struct CloseConfirmation: NSViewRepresentable {
    final class WindowHook: NSView, NSWindowDelegate {
        private weak var previous: (any NSWindowDelegate)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, window.delegate !== self else { return }
            RouterAppDelegate.routingWindow = window
            previous = window.delegate
            window.delegate = self
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            sender.orderOut(nil)
            return false
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || (previous?.responds(to: selector) ?? false)
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            previous?.responds(to: selector) == true ? previous : super.forwardingTarget(for: selector)
        }
    }

    func makeNSView(context: Context) -> WindowHook { WindowHook() }
    func updateNSView(_ view: WindowHook, context: Context) {}
}
