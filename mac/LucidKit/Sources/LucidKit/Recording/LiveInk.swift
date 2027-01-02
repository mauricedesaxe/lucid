import AppKit
import CoreMedia

/// Marks made for one recording, on its clock, saved to annotations.json after every change so that a recording
/// Lucid quit during keeps them.
@MainActor
final class LiveMarks {
    let folder: URL
    private(set) var annotations: RecordingAnnotations
    /// Marks on the overlay now, in the order drawn.
    private(set) var shown: [TimedMark] = []
    /// Why the last save failed, when it did.
    private(set) var saveFailure: String?

    /// Starts the marks with the areas to redact picked before recording and writes them at once. Throws when
    /// they cannot be written, since keyframes made without them would show what they hide.
    init(folder: URL, video: AnnotatedVideo, redactions: [TimedMark]) throws {
        self.folder = folder
        annotations = RecordingAnnotations(video: video, marks: redactions)
        try annotations.write(in: folder)
    }

    /// Adds a mark that appears at `time`, seconds of recording.
    func add(_ mark: StillMark, at time: Double, source: SourceRect) {
        let timed = TimedMark(mark: mark, start: time, source: source)
        annotations.marks.append(timed)
        shown.append(timed)
        save()
    }

    /// Ends every mark on the overlay at `time`, as when the overlay is turned off.
    func hideAll(at time: Double) {
        let ids = Set(shown.map(\.id))
        guard !ids.isEmpty else { return }
        for index in annotations.marks.indices where ids.contains(annotations.marks[index].id) {
            annotations.marks[index].end = max(time, annotations.marks[index].start)
        }
        shown = []
        save()
    }

    /// Writes the file again; a failure is kept and the next change tries again.
    @discardableResult
    func save() -> Bool {
        do {
            try annotations.write(in: folder)
            saveFailure = nil
            return true
        } catch {
            saveFailure = RecordingController.message(for: error)
            return false
        }
    }
}

/// A clear window over the recorded display where marks are drawn with the pointer while recording. Lucid's own
/// windows are left out of every recording, so the overlay never reaches recording.mp4; the marks are saved as
/// vectors and burned in only when exporting.
@MainActor
final class InkOverlay {
    /// Below the recording controls, which stay clickable, and above every ordinary window.
    static let level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)

    private var window: NSWindow?
    private var view: InkOverlayView?

    var isShown: Bool { window != nil }

    /// Covers `screen`. `source` says where the recorded picture is on screen now, in global points from the top
    /// left; `finish` gets each mark drawn, in fractions of that picture.
    func show(
        on screen: NSScreen, tool: @escaping () -> MarkTool, color: @escaping () -> RGBA,
        source: @escaping () -> CGRect?, finish: @escaping (StillMark, SourceRect) -> Void
    ) {
        hide()
        let window = NSPanel(
            contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.level = Self.level
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.setFrame(screen.frame, display: false)
        let view = InkOverlayView(frame: CGRect(origin: .zero, size: screen.frame.size))
        view.screenFrame = screen.frame
        view.tool = tool
        view.color = color
        view.source = source
        view.finish = finish
        window.contentView = view
        window.orderFrontRegardless()
        self.window = window
        self.view = view
    }

    /// The marks drawn on the overlay now, with where the picture sat when each was drawn.
    func showMarks(_ marks: [TimedMark]) {
        view?.marks = marks
        view?.needsDisplay = true
    }

    func hide() {
        window?.orderOut(nil)
        window = nil
        view = nil
    }
}

/// Draws the overlay's marks and the one being dragged, and turns drags into marks.
final class InkOverlayView: NSView {
    var screenFrame = CGRect.zero
    var tool: () -> MarkTool = { .ink }
    var color: () -> RGBA = { RGBA(hex: 0xFF3B30) }
    var source: () -> CGRect? = { nil }
    var finish: (StillMark, SourceRect) -> Void = { _, _ in }
    var marks: [TimedMark] = []
    private var drag: (source: SourceRect, points: [NormalizedPoint])?

    override var isFlipped: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    /// The top of the main display, where global top-left points start.
    private var mainHeight: CGFloat { NSScreen.screens.first?.frame.maxY ?? screenFrame.maxY }

    /// A point in this view as global points from the top-left of the main display.
    func globalPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x + screenFrame.minX, y: mainHeight - (point.y + screenFrame.minY))
    }

    /// A point in global top-left points as a point in this view.
    func viewPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - screenFrame.minX, y: mainHeight - point.y - screenFrame.minY)
    }

    /// Where the recorded picture is in this view now.
    private var sourceInView: CGRect? {
        guard let rect = source() else { return nil }
        let a = viewPoint(CGPoint(x: rect.minX, y: rect.minY)), b = viewPoint(CGPoint(x: rect.maxX, y: rect.maxY))
        return CGRect(corner: a, b)
    }

    override func mouseDown(with event: NSEvent) {
        // A drag that starts outside the recorded picture would be squashed onto its edge, so it draws nothing.
        let location = convert(event.locationInWindow, from: nil)
        guard let rect = source(), sourceInView?.contains(location) == true else { return }
        let source = SourceRect(rect)
        drag = (source, [source.normalized(globalPoint(location))])
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard var current = drag else { return }
        let point = current.source.normalized(globalPoint(convert(event.locationInWindow, from: nil)))
        if tool() == .ink { current.points.append(point) } else { current.points = [current.points[0], point] }
        drag = current
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        defer {
            drag = nil
            needsDisplay = true
        }
        guard let current = drag, let mark = mark(through: current.points, on: current.source) else { return }
        finish(mark, current.source)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        // A thin frame round the recorded picture says drawing is on and where; it is never recorded.
        context.setStrokeColor(NSColor.systemRed.withAlphaComponent(0.7).cgColor)
        context.setLineWidth(4)
        context.stroke((sourceInView ?? bounds).insetBy(dx: -2, dy: -2).intersection(bounds.insetBy(dx: 2, dy: 2)))
        for timed in marks {
            guard let source = timed.source else { continue }
            draw(timed.mark, over: source, in: context)
        }
        if let drag, let mark = mark(through: drag.points, on: drag.source) {
            draw(mark, over: drag.source, in: context)
        }
    }

    /// The mark a drag through `points`, in fractions of the recorded picture at `source`, makes; nil for a click
    /// or a drag too small to show, such as a highlight dragged in a straight line.
    func mark(through points: [NormalizedPoint], on source: SourceRect) -> StillMark? {
        guard let first = points.first, let last = points.last,
            let mark = tool().mark(from: first, to: last, ink: points, color: color()),
            max(mark.box.width, mark.box.height) > 0.002, mark.isBigEnough(on: Self.size(of: source))
        else { return nil }
        return mark
    }

    /// Draws a mark with the still renderer, in a context placed over where the picture sat.
    private func draw(_ mark: StillMark, over source: SourceRect, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: source.x - screenFrame.minX, y: mainHeight - source.y - screenFrame.minY)
        context.scaleBy(x: 1, y: -1)
        StillMarkRenderer.draw(mark, in: context, size: Self.size(of: source))
    }

    /// The recorded picture's size in whole points, the size marks are drawn at over it.
    static func size(of source: SourceRect) -> PixelSize {
        PixelSize(width: max(1, Int(source.width.rounded())), height: max(1, Int(source.height.rounded())))
    }
}

/// Where a recorded window is on screen now, in global points from the top-left of the main display.
func currentWindowFrame(_ id: CGWindowID) -> CGRect? {
    guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first,
        let bounds = info[kCGWindowBounds as String]
    else { return nil }
    return CGRect(dictionaryRepresentation: bounds as! CFDictionary)
}
