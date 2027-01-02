import SwiftUI

/// What a drag or click on the preview does.
public enum MarkTool: String, CaseIterable, Identifiable, Sendable {
    case select
    case arrow
    case box
    case circle
    case ink
    case highlight
    case step
    case text
    case solidMask
    case pixelateMask

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .select: "Select and move"
        case .arrow: "Arrow"
        case .box: "Box"
        case .circle: "Circle"
        case .ink: "Freehand"
        case .highlight: "Highlight"
        case .step: "Numbered step"
        case .text: "Text"
        case .solidMask: "Solid mask"
        case .pixelateMask: "Pixelate mask"
        }
    }

    public var systemImage: String {
        switch self {
        case .select: "cursorarrow"
        case .arrow: "arrow.up.right"
        case .box: "rectangle"
        case .circle: "circle"
        case .ink: "scribble"
        case .highlight: "highlighter"
        case .step: "1.circle.fill"
        case .text: "textformat"
        case .solidMask: "rectangle.fill"
        case .pixelateMask: "checkerboard.rectangle"
        }
    }
}

/// The colours offered for marks.
public enum MarkPalette {
    public static let colors: [RGBA] = [
        RGBA(hex: 0xFF3B30), RGBA(hex: 0xFF9500), RGBA(hex: 0xFFCC00), RGBA(hex: 0x34C759),
        RGBA(hex: 0x0A84FF), RGBA(hex: 0xFFFFFF), RGBA(hex: 0x000000),
    ]
    static let names = ["Red", "Orange", "Yellow", "Green", "Blue", "White", "Black"]
}

extension MarkTool {
    /// The tools the drawing overlay offers while recording.
    public static let live: [MarkTool] = [.ink, .arrow, .box, .highlight]

    /// The mark a drag from `start` to `end` makes, through `ink` for freehand; nil for tools that do not drag.
    func mark(from start: NormalizedPoint, to end: NormalizedPoint, ink: [NormalizedPoint], color: RGBA) -> StillMark? {
        let box = NormalizedRect(corner: start, end)
        let maskColor = RGBA(red: 0.11, green: 0.11, blue: 0.12)
        switch self {
        case .arrow: return StillMark(shape: .arrow(tail: start, head: end), color: color)
        case .ink: return InkStroke(ink).map { StillMark(shape: .ink($0), color: color) }
        case .box: return StillMark(shape: .box(box), color: color)
        case .circle: return StillMark(shape: .circle(box), color: color)
        case .highlight: return StillMark(shape: .highlight(box), color: color)
        case .solidMask: return StillMark(shape: .mask(box, .solid), color: maskColor)
        case .pixelateMask: return StillMark(shape: .mask(box, .pixelate), color: maskColor)
        case .select, .step, .text: return nil
        }
    }

    static func title(for mark: StillMark) -> String {
        switch mark.kind {
        case .mask: mark.mask == .pixelate ? MarkTool.pixelateMask.title : MarkTool.solidMask.title
        case .arrow: MarkTool.arrow.title
        case .box: MarkTool.box.title
        case .circle: MarkTool.circle.title
        case .ink: MarkTool.ink.title
        case .highlight: MarkTool.highlight.title
        case .step: MarkTool.step.title
        case .text: MarkTool.text.title
        }
    }
}

extension StillMark {
    /// Whether a mark just dragged out on a picture `size` pixels big is big enough to keep, so a stray click or a
    /// flat drag leaves no mark: an arrow at least 6 pixels long, a freehand stroke of two points or more, and every
    /// other shape at least 4 pixels each way.
    func isBigEnough(on size: PixelSize) -> Bool {
        let rect = box.pixels(in: size)
        // Fractions of the picture lose a little to rounding, so a drag of exactly 4 pixels can measure 3.999….
        let slack = 1e-6
        switch kind {
        case .arrow: return (rect.width * rect.width + rect.height * rect.height).squareRoot() >= 6 - slack
        case .ink: return points.count >= 2
        default: return rect.width >= 4 - slack && rect.height >= 4 - slack
        }
    }
}

/// Draws the mark being drawn or moved, and the selection, over the preview until the render catches up.
struct MarksOverlay: View {
    let model: StillEditorModel
    let viewScale: CGFloat

    var body: some View {
        Canvas { context, _ in
            if let draft = model.draft, model.tool != .select {
                drawDraft(draft, in: &context)
            }
            if let selected = model.draft ?? model.selectedMark, model.tool == .select,
                let rect = viewRect(selected.box)
            {
                context.stroke(
                    Path(rect.insetBy(dx: -4, dy: -4)), with: .color(.accentColor),
                    style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
            }
        }
        .allowsHitTesting(false)
    }

    func viewPoint(_ point: NormalizedPoint) -> CGPoint? {
        model.canvasPoint(for: point).map { CGPoint(x: $0.x * viewScale, y: $0.y * viewScale) }
    }

    func viewRect(_ box: NormalizedRect) -> CGRect? {
        guard let a = viewPoint(NormalizedPoint(x: box.x, y: box.y)),
            let b = viewPoint(NormalizedPoint(x: box.maxX, y: box.maxY))
        else { return nil }
        return CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
    }

    func drawDraft(_ mark: StillMark, in context: inout GraphicsContext) {
        let color = Color(cgColor: mark.color.cgColor)
        let style = StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round)
        guard let rect = viewRect(mark.box) else { return }
        switch mark.kind {
        case .arrow, .ink:
            var path = Path()
            let points = mark.points.compactMap(viewPoint)
            guard let first = points.first else { return }
            path.move(to: first)
            for point in points.dropFirst() { path.addLine(to: point) }
            context.stroke(path, with: .color(color), style: style)
        case .box:
            context.stroke(Path(roundedRect: rect, cornerRadius: 3), with: .color(color), style: style)
        case .circle:
            context.stroke(Path(ellipseIn: rect), with: .color(color), style: style)
        case .highlight:
            context.fill(Path(rect), with: .color(color.opacity(0.35)))
        case .mask:
            context.fill(Path(rect), with: .color(.black.opacity(0.6)))
            context.stroke(Path(rect), with: .color(.white), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        case .step, .text:
            break
        }
    }
}
