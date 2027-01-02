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
                    withAttributes: [
                        .foregroundColor: NSColor.white,
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium),
                    ])
            } else {
                let hint = "Drag to choose the area to record. Press Escape to cancel." as NSString
                let attributes: [NSAttributedString.Key: Any] = [
                    .foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 18, weight: .medium),
                ]
                let size = hint.size(withAttributes: attributes)
                hint.draw(
                    at: CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2),
                    withAttributes: attributes)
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
            selection =
                CGRect(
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
            done?(
                CGRect(
                    x: selection.minX, y: bounds.height - selection.maxY, width: selection.width,
                    height: selection.height))
        }

        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 { done?(nil) } else { super.keyDown(with: event) }
        }
    }
}

/// Lets a person drag out areas to redact on one screen before recording. Each drag adds an area; a click on an
/// area removes it. Return keeps them, Escape cancels.
@MainActor
enum RedactionSelector {
    /// The areas in global points from the top-left of the main display, or nil when cancelled.
    static func select(on screen: NSScreen, keeping existing: [CGRect]) async -> [CGRect]? {
        await withCheckedContinuation { continuation in
            let window = RedactionWindow(screen: screen, existing: existing) { areas in
                continuation.resume(returning: areas)
            }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
    }

    private final class RedactionWindow: NSWindow {
        init(screen: NSScreen, existing: [CGRect], done: @escaping ([CGRect]?) -> Void) {
            super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            level = .screenSaver
            isOpaque = false
            backgroundColor = .clear
            isReleasedWhenClosed = false
            setFrame(screen.frame, display: true)
            let view = RedactionView(frame: CGRect(origin: .zero, size: screen.frame.size))
            view.screenFrame = screen.frame
            view.areas = existing.map(view.localRect)
            view.done = { [weak self] areas in
                self?.orderOut(nil)
                done(areas)
            }
            contentView = view
            makeFirstResponder(view)
        }

        override var canBecomeKey: Bool { true }
    }

    private final class RedactionView: NSView {
        var done: (([CGRect]?) -> Void)?
        var screenFrame = CGRect.zero
        /// Areas in this view's own points, y up.
        var areas: [CGRect] = []
        private var origin: CGPoint?
        private var dragging: CGRect?

        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

        private var mainHeight: CGFloat { NSScreen.screens.first?.frame.maxY ?? screenFrame.maxY }

        /// A global top-left rectangle in this view's points.
        func localRect(_ global: CGRect) -> CGRect {
            CGRect(
                x: global.minX - screenFrame.minX, y: mainHeight - global.maxY - screenFrame.minY, width: global.width,
                height: global.height)
        }

        /// This view's rectangle in global top-left points.
        func globalRect(_ local: CGRect) -> CGRect {
            CGRect(
                x: local.minX + screenFrame.minX, y: mainHeight - (local.maxY + screenFrame.minY), width: local.width,
                height: local.height)
        }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.black.withAlphaComponent(0.25).setFill()
            bounds.fill()
            for area in areas + [dragging].compactMap(\.self) {
                NSColor(calibratedRed: 0.11, green: 0.11, blue: 0.12, alpha: 0.85).setFill()
                area.fill()
                NSColor.white.setStroke()
                let border = NSBezierPath(rect: area.insetBy(dx: -0.5, dy: -0.5))
                border.lineWidth = 1
                border.stroke()
            }
            let hint =
                areas.isEmpty
                ? "Drag over what to hide from the whole recording. Press Return when done, Escape to cancel."
                : "Drag to add another area, click one to remove it. Press Return when done, Escape to cancel."
            let attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 16, weight: .medium),
            ]
            let size = (hint as NSString).size(withAttributes: attributes)
            (hint as NSString).draw(
                at: CGPoint(x: bounds.midX - size.width / 2, y: bounds.maxY - 80), withAttributes: attributes)
        }

        override func mouseDown(with event: NSEvent) {
            origin = convert(event.locationInWindow, from: nil)
            dragging = nil
        }

        override func mouseDragged(with event: NSEvent) {
            guard let origin else { return }
            let point = convert(event.locationInWindow, from: nil)
            dragging =
                CGRect(
                    x: min(origin.x, point.x), y: min(origin.y, point.y), width: abs(point.x - origin.x),
                    height: abs(point.y - origin.y)
                )
                .integral
            needsDisplay = true
        }

        override func mouseUp(with event: NSEvent) {
            defer {
                origin = nil
                dragging = nil
                needsDisplay = true
            }
            if let dragging, dragging.width >= 4, dragging.height >= 4 {
                areas.append(dragging)
            } else if let origin, let index = areas.lastIndex(where: { $0.contains(origin) }) {
                areas.remove(at: index)
            }
        }

        override func keyDown(with event: NSEvent) {
            switch Int(event.keyCode) {
            case 53: done?(nil)
            case 36, 76: done?(areas.map(globalRect))
            default: super.keyDown(with: event)
            }
        }
    }
}
