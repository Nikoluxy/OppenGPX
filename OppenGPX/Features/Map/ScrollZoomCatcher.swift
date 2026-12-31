#if os(macOS)
import AppKit
import SwiftUI

/// Reports scroll-wheel / two-finger-scroll events over its area (SwiftUI has no scroll gesture on macOS). It never
/// takes hits, so the drag and pinch gestures of the view below keep working; a local event monitor consumes the
/// scroll events that fall inside its bounds.
struct ScrollZoomCatcher: NSViewRepresentable {
    /// `deltaY` is positive when scrolling up; `location` is in the view's top-left coordinates; `precise` is true for trackpads.
    let onScroll: (_ deltaY: CGFloat, _ location: CGPoint, _ precise: Bool) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.onScroll = onScroll
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.onScroll = onScroll
    }

    final class CatcherView: NSView {
        var onScroll: ((CGFloat, CGPoint, Bool) -> Void)?
        private var monitor: Any?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self else { return event }
                let consumed = MainActor.assumeIsolated { self.handle(event) }
                return consumed ? nil : event
            }
        }

        /// True when the event was a scroll inside this view and has been turned into a zoom.
        private func handle(_ event: NSEvent) -> Bool {
            guard event.window === window else { return false }
            let location = convert(event.locationInWindow, from: nil)
            guard bounds.contains(location), event.scrollingDeltaY != 0 else { return false }
            onScroll?(event.scrollingDeltaY, location, event.hasPreciseScrollingDeltas)
            return true
        }
    }
}
#endif
