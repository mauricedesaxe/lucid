import AppKit

/// Lets a person drag out the area to record on one screen. Escape cancels.
@MainActor
enum RegionSelector {
    /// The dragged rectangle in points from the screen's top-left corner, or nil when cancelled.
    static func select(on screen: NSScreen) async -> CGRect? {
        await withCheckedContinuation { continuation in
            let window = SelectionWindow(screen: screen) { rect in continuation.resume(returning: rect) }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
    }

    private final class SelectionWindow: NSWindow {
        init(screen: NSScreen, done: @escaping (CGRect?) -> Void) {
            super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            level = .screenSaver
            isOpaque = false
            backgroundColor = .clear
            isReleasedWhenClosed = false
            ignoresMouseEvents = false
            setFrame(screen.frame, display: true)
            let view = SelectionView(frame: CGRect(origin: .zero, size: screen.frame.size))
            view.done = { [weak self] rect in
                self?.orderOut(nil)
                done(rect)
            }
            contentView = view
            makeFirstResponder(view)
        }

        override var canBecomeKey: Bool { true }
    }

    private final class SelectionView: NSView {
        var done: ((CGRect?) -> Void)?
        private var origin: CGPoint?
        private var selection: CGRect?

        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.black.withAlphaComponent(0.35).setFill()
            bounds.fill()
            if let selection {
                NSColor.clear.setFill()
                selection.fill(using: .copy)
                NSColor.white.setStroke()
                let border = NSBezierPath(rect: selection.insetBy(dx: -0.5, dy: -0.5))
                border.lineWidth = 1
                border.stroke()
                let label = "\(Int(selection.width)) × \(Int(selection.height))" as NSString
                label.draw(
                    at: CGPoint(x: selection.minX + 6, y: selection.maxY + 6),
                    withAttributes: [.foregroundColor: NSColor.white, .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)])
            } else {
                let hint = "Drag to choose the area to record. Press Escape to cancel." as NSString
                let attributes: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 18, weight: .medium)]
                let size = hint.size(withAttributes: attributes)
                hint.draw(at: CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attributes)
            }
        }

        override func mouseDown(with event: NSEvent) {
            origin = convert(event.locationInWindow, from: nil)
            selection = nil
            needsDisplay = true
        }

        override func mouseDragged(with event: NSEvent) {
            guard let origin else { return }
            let point = convert(event.locationInWindow, from: nil)
            selection = CGRect(
                x: min(origin.x, point.x), y: min(origin.y, point.y),
                width: abs(point.x - origin.x), height: abs(point.y - origin.y)
            ).integral
            needsDisplay = true
        }

        override func mouseUp(with event: NSEvent) {
            guard let selection, selection.width >= 16, selection.height >= 16 else {
                self.selection = nil
                needsDisplay = true
                return
            }
            // AppKit counts up from the bottom; ScreenCaptureKit counts down from the top.
            done?(CGRect(x: selection.minX, y: bounds.height - selection.maxY, width: selection.width, height: selection.height))
        }

        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 { done?(nil) } else { super.keyDown(with: event) }
        }
    }
}
