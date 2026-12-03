import AppKit
import SwiftUI

/// AppKit bridge view that intercepts scroll wheel / trackpad gestures over a slider
/// while letting pointer clicks and drags pass through to SwiftUI gestures underneath.
struct ScrollWheelCaptureView: NSViewRepresentable {
    var isEnabled: Bool = true
    let onDelta: @MainActor (Float) -> Void

    func makeNSView(context: Context) -> ScrollCaptureNSView {
        let view = ScrollCaptureNSView()
        view.isEnabled = isEnabled
        view.onDelta = onDelta
        return view
    }

    func updateNSView(_ nsView: ScrollCaptureNSView, context: Context) {
        nsView.isEnabled = isEnabled
        nsView.onDelta = onDelta
    }
}

/// Custom `NSView` subclass handling scroll wheel events exclusively within its bounds.
final class ScrollCaptureNSView: NSView {
    var isEnabled: Bool = true
    var onDelta: (@MainActor (Float) -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isEnabled, NSApplication.shared.currentEvent?.type == .scrollWheel else {
            return nil
        }
        return super.hitTest(point)
    }

    override func scrollWheel(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        guard isEnabled,
              bounds.contains(localPoint),
              event.momentumPhase == [] else {
            super.scrollWheel(with: event)
            return
        }

        let rawDelta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
            ? event.scrollingDeltaX
            : event.scrollingDeltaY

        guard abs(rawDelta) > 0.0001 else {
            super.scrollWheel(with: event)
            return
        }

        let scale: Float = event.hasPreciseScrollingDeltas ? 0.004 : 0.04
        onDelta?(Float(rawDelta) * scale)
    }
}
