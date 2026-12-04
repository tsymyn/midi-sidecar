import AppKit
import SwiftUI

@MainActor
final class RouterAppDelegate: NSObject, NSApplicationDelegate {
    static var confirmedWindowClose = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Self.confirmedWindowClose {
            Self.confirmedWindowClose = false
            return .terminateNow
        }
        return confirmStop("Quit MIDI Sidecar?") ? .terminateNow : .terminateCancel
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        Self.confirmedWindowClose
    }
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
            previous = window.delegate
            window.delegate = self
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            guard previous?.windowShouldClose?(sender) ?? true, confirmStop("Close MIDI Sidecar?") else {
                return false
            }
            RouterAppDelegate.confirmedWindowClose = true
            return true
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
