import AppKit
import SwiftUI

struct CanvasNavigation: NSViewRepresentable {
    var pan: (CGSize) -> Void
    var magnify: (CGFloat, CGPoint) -> Void

    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: Surface, context: Context) {
        view.pan = pan
        view.magnify = magnify
    }

    static func dismantleNSView(_ view: Surface, coordinator: ()) {
        view.stopMonitoring()
    }

    final class Surface: NSView {
        var pan: ((CGSize) -> Void)?
        var magnify: ((CGFloat, CGPoint) -> Void)?
        private var monitor: Any?
        private var drag: (button: Int, point: CGPoint)?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            let events: NSEvent.EventTypeMask = [
                .scrollWheel, .magnify, .leftMouseDown, .leftMouseDragged, .leftMouseUp,
                .otherMouseDown, .otherMouseDragged, .otherMouseUp
            ]
            monitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            drag = nil
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let window, event.window === window, window.attachedSheet == nil, NSApp.modalWindow == nil else {
                return event
            }
            let point = convert(event.locationInWindow, from: nil)
            switch event.type {
            case .leftMouseDown, .otherMouseDown:
                drag = nil
                guard bounds.contains(point) else { return event }
                let commandDrag = event.type == .leftMouseDown && event.modifierFlags.contains(.command)
                let middleDrag = event.type == .otherMouseDown && event.buttonNumber == 2
                guard commandDrag || middleDrag else { return event }
                drag = (event.buttonNumber, point)
            case .leftMouseDragged, .otherMouseDragged:
                guard let previous = drag, previous.button == event.buttonNumber else { return event }
                drag = (previous.button, point)
                pan?(CGSize(width: point.x - previous.point.x, height: point.y - previous.point.y))
            case .leftMouseUp, .otherMouseUp:
                guard drag?.button == event.buttonNumber else { return event }
                drag = nil
            case .scrollWheel:
                guard bounds.contains(point) else { return event }
                // Trackpads report pixels; traditional wheels report line increments.
                let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 18
                pan?(CGSize(width: event.scrollingDeltaX * multiplier, height: event.scrollingDeltaY * multiplier))
            case .magnify:
                guard bounds.contains(point) else { return event }
                magnify?(1 + event.magnification, point)
            default:
                return event
            }
            return nil
        }
    }
}
