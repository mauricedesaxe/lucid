import AppKit
import ImageIO
import Observation
import SwiftUI

/// One screenshot open in the still editor: its marks, its style, the latest render, and export and copy.
@MainActor
@Observable
public final class StillEditorModel {
    public let item: LibraryItem
    public var style: StillStyle {
        didSet {
            guard style != oldValue else { return }
            store.save(style)
            scheduleRender()
        }
    }

    /// The marks on the screenshot, drawn in order; masks are burned in underneath all of them.
    public private(set) var marks: [StillMark] = []
    /// What a drag on the preview draws.
    public var tool: MarkTool = .arrow {
        didSet { if tool != .select { selection = nil } }
    }
    /// The colour of new marks.
    public var color: RGBA = MarkPalette.colors[0]
    public var selection: StillMark.ID?
    /// The mark being drawn or moved, shown over the preview until the drag ends.
    public private(set) var draft: StillMark?
    /// Set when the saved marks could not be read: marking is off so the file is never overwritten.
    public private(set) var marksProblem: String?

    public private(set) var rendered: StyledStill?
    public private(set) var failure: String?
    /// What the last export or copy did, shown under the buttons.
    public private(set) var status: String?

    @ObservationIgnored private let library: CaptureLibrary
    @ObservationIgnored private let store: StillStyleStore
    @ObservationIgnored private let source: CGImage?
    @ObservationIgnored private let scale: CGFloat
    @ObservationIgnored private let wallpaper: CGImage?
    /// What `rendered` shows.
    @ObservationIgnored private var renderedInput: RenderInput?
    /// How balancing trims the screenshot, which no mark or control changes, worked out once.
    @ObservationIgnored private var crop: BalanceCrop??
    /// The last marks burned in, reused while only the style changes.
    @ObservationIgnored private var burned: (marks: [StillMark], image: RedactedImage)?
    @ObservationIgnored private var rendering = false
    /// The newest input waiting for the render in flight to finish.
    @ObservationIgnored private var pending: RenderInput?
    @ObservationIgnored private var history: [[StillMark]] = []
    /// The mark whose text or note the last edit changed, so typing makes one undo step.
    @ObservationIgnored private var lastEdited: StillMark.ID?
    @ObservationIgnored private var dragStart: NormalizedPoint?
    @ObservationIgnored private var moving: StillMark?

    struct RenderInput: Equatable, Sendable {
        var style: StillStyle
        var marks: [StillMark]
    }

    public init(item: LibraryItem, library: CaptureLibrary, store: StillStyleStore = StillStyleStore(), wallpaper: CGImage? = nil) {
        self.item = item
        self.library = library
        self.store = store
        self.wallpaper = wallpaper
        style = store.style
        if let (image, scale) = Self.load(item.url) {
            source = image
            self.scale = scale
        } else {
            source = nil
            scale = 1
            failure = "Lucid could not open \(item.url.lastPathComponent). It may have been moved or deleted."
        }
        do {
            marks = try StillAnnotations.read(for: item.url)?.marks ?? []
        } catch {
            marksProblem = "Lucid could not read the marks saved for this screenshot. Marking, copy and export are off, and that file is left as it is."
        }
        scheduleRender()
    }

    /// False when the screenshot could not be read, so the editor shows that instead of waiting for a render.
    public var canRender: Bool { source != nil }

    /// False when the screenshot or its saved marks could not be read.
    public var canMark: Bool { source != nil && marksProblem == nil }

    /// Whether the wallpaper background has a wallpaper to blur, or falls back to a gradient.
    public var hasWallpaper: Bool { wallpaper != nil }

    public var canUndo: Bool { !history.isEmpty }

    /// True between the start and end of a drag or click on the preview.
    public var isDragging: Bool { dragStart != nil }

    public var selectedMark: StillMark? { marks.first { $0.id == selection } }

    /// The screenshot's size in pixels.
    var imageSize: PixelSize { PixelSize(width: source?.width ?? 1, height: source?.height ?? 1) }

    /// Renders off the main thread, one render at a time: changes made meanwhile collapse into the newest input,
    /// which renders next, so dragging a slider never queues a render per step.
    private func scheduleRender() {
        guard source != nil else { return }
        pending = RenderInput(style: style, marks: marks)
        if !rendering { startNextRender() }
    }

    private func startNextRender() {
        guard let next = pending, let source else { return }
        pending = nil
        rendering = true
        let scale = scale
        let wallpaper = wallpaper
        let crop = crop
        let reuse = burned?.marks == next.marks ? burned?.image : nil
        Task.detached(priority: .userInitiated) { [weak self] in
            let crop = crop ?? StillRenderer.balanceCrop(source)
            let redacted = reuse ?? StillMarkRenderer.burn(next.marks, into: source)
            let still = redacted.flatMap { Self.render($0, crop: crop, style: next.style, scale: scale, wallpaper: wallpaper) }
            await self?.finish(still, input: next, crop: crop, redacted: redacted)
        }
    }

    private func finish(_ still: StyledStill?, input: RenderInput, crop: BalanceCrop?, redacted: RedactedImage?) {
        rendering = false
        self.crop = .some(crop)
        if let redacted { burned = (input.marks, redacted) }
        rendered = still
        renderedInput = input
        if still == nil { failure = "Lucid could not style this screenshot." }
        startNextRender()
    }

    nonisolated static func render(_ redacted: RedactedImage, crop: BalanceCrop?, style: StillStyle, scale: CGFloat, wallpaper: CGImage?) -> StyledStill? {
        let crop = style.balance ? crop : nil
        return StillRenderer.balanced(redacted, crop: crop).flatMap {
            StillRenderer.render(card: $0, cardOrigin: crop?.cardOrigin ?? .zero, scale: scale, style: style, wallpaper: wallpaper)
        }
    }

    /// The render of the current style and marks: the preview when it is up to date, otherwise a fresh one.
    /// Nil while the saved marks cannot be read, since the masks they may hold are unknown.
    public func currentRender() async -> StyledStill? {
        guard marksProblem == nil else {
            failure = marksProblem
            return nil
        }
        let input = RenderInput(style: style, marks: marks)
        if let rendered, renderedInput == input { return rendered }
        guard let source else { return nil }
        let scale = scale
        let wallpaper = wallpaper
        let crop = crop
        return await Task.detached(priority: .userInitiated) {
            StillMarkRenderer.burn(input.marks, into: source).flatMap {
                Self.render($0, crop: crop ?? StillRenderer.balanceCrop(source), style: input.style, scale: scale, wallpaper: wallpaper)
            }
        }.value
    }

    /// Saves the styled PNG into the library beside the original, which stays as it was.
    @discardableResult
    public func export() async -> LibraryItem? {
        guard let still = await currentRender() else { return nil }
        do {
            let saved = try library.saveStyled(still, from: item)
            status = "Saved \(saved.url.lastPathComponent)"
            return saved
        } catch {
            failure = error.localizedDescription
            return nil
        }
    }

    /// Puts the styled PNG on the pasteboard.
    public func copy(to pasteboard: NSPasteboard = .general) async {
        guard let still = await currentRender(), let data = StillRenderer.pngData(still) else {
            if failure == nil { failure = "Lucid could not copy this screenshot." }
            return
        }
        library.copy(png: data, to: pasteboard)
        status = "Copied \(still.layout.canvas.description) px PNG"
    }

    // MARK: Marks

    /// Replaces the marks, saves them beside the screenshot and renders them.
    public func setMarks(_ next: [StillMark], undoable: Bool = true) {
        guard canMark, next != marks else { return }
        if undoable {
            history.append(marks)
            lastEdited = nil
        }
        marks = next
        if let selection, !next.contains(where: { $0.id == selection }) { self.selection = nil }
        save()
        scheduleRender()
    }

    private func save() {
        guard let source else { return }
        let annotations = StillAnnotations(image: AnnotatedImage(name: item.url.lastPathComponent, width: source.width, height: source.height), marks: marks)
        do {
            try library.saveAnnotations(annotations, for: item)
        } catch {
            failure = "Lucid could not save the marks: \(error.localizedDescription)"
        }
    }

    public func undo() {
        guard canMark, let previous = history.popLast() else { return }
        setMarks(previous, undoable: false)
    }

    public func deleteSelected() {
        guard let selection else { return }
        setMarks(marks.filter { $0.id != selection })
    }

    /// Changes the selected mark; consecutive edits of the same mark's text or note make one undo step.
    public func editSelected(_ change: (inout StillMark) -> Void) {
        guard let index = marks.firstIndex(where: { $0.id == selection }) else { return }
        var mark = marks[index]
        change(&mark)
        if case .text(let box, let words) = mark.shape {
            mark.shape = .text(textBox(words, origin: NormalizedPoint(x: box.x, y: box.y), height: box.height), words)
        }
        var next = marks
        next[index] = mark
        let coalesce = lastEdited == mark.id
        setMarks(next, undoable: !coalesce)
        lastEdited = mark.id
    }

    /// Sets the colour of new marks, and of the selected mark.
    public func choose(_ color: RGBA) {
        self.color = color
        if selectedMark.map({ $0.kind != .mask }) == true { editSelected { $0.color = color } }
    }

    /// The screenshot point under a canvas pixel of the current render, or nil before the first render.
    public func normalized(forCanvas point: CGPoint) -> NormalizedPoint? {
        guard let rendered else { return nil }
        let point = rendered.sourcePoint(forCanvas: point)
        // Kept on the part of the screenshot the card shows, so no mark lands where it would never be drawn.
        let shown = rendered.cardSourceRect.intersection(CGRect(x: 0, y: 0, width: imageSize.width, height: imageSize.height))
        let x = min(max(point.x, shown.minX), shown.maxX)
        let y = min(max(point.y, shown.minY), shown.maxY)
        return NormalizedPoint(x: x / Double(imageSize.width), y: y / Double(imageSize.height))
    }

    /// The canvas pixel over a screenshot point, in the current render.
    public func canvasPoint(for point: NormalizedPoint) -> CGPoint? {
        rendered?.canvasPoint(forSource: CGPoint(x: point.x * Double(imageSize.width), y: point.y * Double(imageSize.height)))
    }

    /// Starts a drag or click on the preview at a screenshot point.
    public func beginDrag(at rawPoint: NormalizedPoint) {
        guard canMark else { return }
        let point = rawPoint.clamped
        dragStart = point
        lastEdited = nil
        switch tool {
        case .select:
            let hit = hitTest(rawPoint)
            selection = hit?.id
            moving = hit
            draft = hit
        case .step, .text:
            draft = nil
        default:
            draft = makeMark(from: point, to: point, ink: [point])
        }
    }

    public func continueDrag(to rawPoint: NormalizedPoint) {
        guard let start = dragStart else { return }
        let point = rawPoint.clamped
        switch tool {
        case .select:
            if let moving { draft = moving.moved(dx: rawPoint.x - start.x, dy: rawPoint.y - start.y) }
        case .step, .text:
            break
        case .ink:
            var points = draft?.points ?? [start]
            if let last = points.last, pixelDistance(last, point) >= 2 { points.append(point) }
            draft = makeMark(from: start, to: point, ink: points)
        default:
            draft = makeMark(from: start, to: point, ink: [])
        }
    }

    public func endDrag(at rawPoint: NormalizedPoint) {
        continueDrag(to: rawPoint)
        defer {
            dragStart = nil
            moving = nil
            draft = nil
        }
        guard let start = dragStart else { return }
        let point = rawPoint.clamped
        switch tool {
        case .select:
            if let moved = draft, let moving, moved != moving, let index = marks.firstIndex(where: { $0.id == moved.id }) {
                var next = marks
                next[index] = moved
                setMarks(next)
            }
        case .step:
            let diameter = max(24, 0.045 * Double(min(imageSize.width, imageSize.height)))
            let number = (marks.compactMap(\.number).max() ?? 0) + 1
            guard let step = StepNumber(number) else { return }
            add(StillMark(shape: .step(centeredBox(at: point, pixels: diameter), number: step), color: color))
        case .text:
            let fontSize = max(14, 0.03 * Double(min(imageSize.width, imageSize.height)))
            let height = fontSize * 1.25 / Double(imageSize.height)
            let mark = StillMark(shape: .text(textBox("Text", origin: point, height: min(height, 1)), "Text"), color: color)
            add(mark)
            tool = .select
            selection = mark.id
        default:
            if let mark = draft, isBigEnough(mark, from: start, to: point) { add(mark) }
        }
    }

    private func add(_ mark: StillMark) {
        setMarks(marks + [mark])
    }

    /// The topmost mark at a point, allowing a few pixels of slack.
    func hitTest(_ point: NormalizedPoint) -> StillMark? {
        let slack = 8 / Double(max(imageSize.width, imageSize.height))
        return marks.last { $0.box.contains(point, margin: slack) }
    }

    func makeMark(from start: NormalizedPoint, to end: NormalizedPoint, ink: [NormalizedPoint]) -> StillMark? {
        let box = NormalizedRect(corner: start, end)
        switch tool {
        case .arrow: return StillMark(shape: .arrow(tail: start, head: end), color: color)
        case .ink: return InkStroke(ink).map { StillMark(shape: .ink($0), color: color) }
        case .box: return StillMark(shape: .box(box), color: color)
        case .circle: return StillMark(shape: .circle(box), color: color)
        case .highlight: return StillMark(shape: .highlight(box), color: color)
        case .solidMask: return StillMark(shape: .mask(box, .solid), color: RGBA(red: 0.11, green: 0.11, blue: 0.12))
        case .pixelateMask: return StillMark(shape: .mask(box, .pixelate), color: RGBA(red: 0.11, green: 0.11, blue: 0.12))
        case .select, .step, .text: return nil
        }
    }

    /// A drag shorter than a few pixels draws nothing, so a stray click leaves no mark.
    func isBigEnough(_ mark: StillMark, from start: NormalizedPoint, to end: NormalizedPoint) -> Bool {
        switch mark.kind {
        case .arrow: return pixelDistance(start, end) >= 6
        case .ink: return mark.points.count >= 2
        default:
            let rect = mark.box.pixels(in: imageSize)
            return rect.width >= 4 && rect.height >= 4
        }
    }

    func pixelDistance(_ a: NormalizedPoint, _ b: NormalizedPoint) -> Double {
        let dx = (a.x - b.x) * Double(imageSize.width)
        let dy = (a.y - b.y) * Double(imageSize.height)
        return (dx * dx + dy * dy).squareRoot()
    }

    /// A square of `pixels` centred on a point, moved inside the screenshot.
    func centeredBox(at point: NormalizedPoint, pixels: Double) -> NormalizedRect {
        let width = min(pixels / Double(imageSize.width), 1)
        let height = min(pixels / Double(imageSize.height), 1)
        return NormalizedRect(
            x: min(max(point.x - width / 2, 0), 1 - width), y: min(max(point.y - height / 2, 0), 1 - height),
            width: width, height: height
        )
    }

    /// The box of a one-line text mark: as wide as its words at the height's font size, inside the screenshot.
    func textBox(_ text: String, origin: NormalizedPoint, height: Double) -> NormalizedRect {
        let fontSize = StillMarkRenderer.textFontSize(forBoxHeight: height * Double(imageSize.height))
        let width = min(max(StillMarkRenderer.textWidth(text, fontSize: fontSize), 1) / Double(imageSize.width), 1)
        return NormalizedRect(x: min(origin.x, 1 - width), y: min(origin.y, 1 - height), width: width, height: height)
    }

    public func dismissFailure() { failure = nil }

    /// The image and its pixels per point, from the PNG's recorded resolution.
    nonisolated static func load(_ url: URL) -> (CGImage, CGFloat)? {
        guard
            let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let dpi = (properties?[kCGImagePropertyDPIWidth] as? Double) ?? 72
        return (image, max(1, (dpi / 72).rounded()))
    }

    /// The main display's desktop picture, decoded at most 2048 px wide, or nil when macOS gives none.
    public static func currentWallpaper() -> CGImage? {
        guard
            let screen = NSScreen.main,
            let url = NSWorkspace.shared.desktopImageURL(for: screen),
            let source = CGImageSourceCreateWithURL(url as CFURL, nil)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
