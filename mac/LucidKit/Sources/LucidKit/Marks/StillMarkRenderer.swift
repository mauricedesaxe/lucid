import CoreGraphics
import CoreText
import Foundation
import ImageIO

/// A screenshot's pixels with its masks burned in and its marks drawn. The still renderer, exports, copies,
/// thumbnails and text reading take only this type, so nothing downstream can start from the unmasked original.
public struct RedactedImage: @unchecked Sendable {
    public let image: CGImage

    fileprivate init(_ image: CGImage) {
        self.image = image
    }

    /// An image made only from these pixels, such as a crop, a resize or a copy onto a background, which keeps
    /// their redaction.
    func derived(_ make: (CGImage) -> CGImage?) -> RedactedImage? {
        make(image).map(RedactedImage.init)
    }
}

/// Burns masks into a screenshot's pixels and draws its marks on top, at the screenshot's full resolution.
public enum StillMarkRenderer {
    /// The colour of a solid mask.
    static let solidMaskColor = RGBA8(r: 28, g: 28, b: 30, a: 255)

    /// `source` with every mask burned into its pixels first, then every other mark drawn over it in order.
    /// With no marks the screenshot is returned as it is.
    public static func burn(_ marks: [StillMark], into source: CGImage) -> RedactedImage? {
        guard !marks.isEmpty else { return RedactedImage(source) }
        guard var pixels = PixelBuffer(source) else { return nil }
        for mark in marks where mark.kind == .mask {
            applyMask(mark, to: &pixels)
        }
        let size = PixelSize(width: pixels.width, height: pixels.height)
        let image = pixels.bytes.withUnsafeMutableBytes { raw -> CGImage? in
            guard
                let context = CGContext(
                    data: raw.baseAddress, width: size.width, height: size.height, bitsPerComponent: 8,
                    bytesPerRow: size.width * 4,
                    space: StillRenderer.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            else { return nil }
            // The buffer's first row is the top of the image; flip so marks are drawn with y counted down.
            context.translateBy(x: 0, y: CGFloat(size.height))
            context.scaleBy(x: 1, y: -1)
            for mark in marks where mark.kind != .mask {
                draw(mark, in: context, size: size)
            }
            return context.makeImage()
        }
        return image.map(RedactedImage.init)
    }

    /// The screenshot at `url` with the marks saved beside it burned in, and its pixels per point.
    /// Throws when a marks file is there but cannot be read, so a screenshot whose masks are unknown is never shown.
    public static func redacted(at url: URL) throws -> (image: RedactedImage, scale: CGFloat) {
        guard let (source, scale) = StillEditorModel.load(url) else { throw RedactionError.cannotOpen(url) }
        let marks = try StillAnnotations.read(for: url)?.marks ?? []
        guard let image = burn(marks, into: source) else { throw RedactionError.cannotOpen(url) }
        return (image, scale)
    }

    /// The whole pixels a mask covers, grown outward so a partly covered pixel is hidden too.
    static func maskPixels(_ box: NormalizedRect, in size: PixelSize) -> PixelRect? {
        let rect = box.pixels(in: size)
        let minX = max(0, Int(rect.minX.rounded(.down)))
        let minY = max(0, Int(rect.minY.rounded(.down)))
        let maxX = min(size.width, Int(rect.maxX.rounded(.up)))
        let maxY = min(size.height, Int(rect.maxY.rounded(.up)))
        guard maxX > minX, maxY > minY else { return nil }
        return PixelRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Pixelate blocks: a third of the mask's shorter side, so even one line of text becomes at most three rows of
    /// blocks, and never smaller than 1/64 of the screenshot's shorter side or 8 px.
    static func blockSize(for mask: PixelRect, in size: PixelSize) -> Int {
        max(8, Int((Double(min(mask.width, mask.height)) / 3).rounded(.up)), min(size.width, size.height) / 64)
    }

    static func applyMask(_ mark: StillMark, to pixels: inout PixelBuffer) {
        let size = PixelSize(width: pixels.width, height: pixels.height)
        guard let area = maskPixels(mark.box, in: size) else { return }
        switch mark.mask ?? .solid {
        case .solid:
            fill(area, with: solidMaskColor, in: &pixels)
        case .pixelate:
            // Every block takes the whole mask's average plus seeded variation, so no block keeps what was under it.
            let mean = average(area, of: pixels)
            var noise = SplitMix64(seed: mark.id)
            let block = blockSize(for: area, in: size)
            for top in stride(from: area.y, to: area.y + area.height, by: block) {
                for left in stride(from: area.x, to: area.x + area.width, by: block) {
                    let cell = PixelRect(
                        x: left, y: top,
                        width: min(block, area.x + area.width - left), height: min(block, area.y + area.height - top)
                    )
                    fill(cell, with: mean.shifted(by: Int(noise.next() % 25) - 12), in: &pixels)
                }
            }
        }
    }

    static func average(_ rect: PixelRect, of pixels: PixelBuffer) -> RGBA8 {
        var sums = [Int](repeating: 0, count: 4)
        for y in rect.y..<(rect.y + rect.height) {
            for x in rect.x..<(rect.x + rect.width) {
                let i = (y * pixels.width + x) * 4
                for channel in 0..<4 { sums[channel] += Int(pixels.bytes[i + channel]) }
            }
        }
        let count = rect.width * rect.height
        let mean = sums.map { UInt8(($0 + count / 2) / count) }
        return RGBA8(r: mean[0], g: mean[1], b: mean[2], a: mean[3])
    }

    static func fill(_ rect: PixelRect, with color: RGBA8, in pixels: inout PixelBuffer) {
        for y in rect.y..<(rect.y + rect.height) {
            for x in rect.x..<(rect.x + rect.width) {
                let i = (y * pixels.width + x) * 4
                pixels.bytes[i] = color.r
                pixels.bytes[i + 1] = color.g
                pixels.bytes[i + 2] = color.b
                pixels.bytes[i + 3] = color.a
            }
        }
    }

    /// Stroke width in pixels for a mark on an image of `size`.
    static func strokeWidth(_ mark: StillMark, in size: PixelSize) -> CGFloat {
        max(1, mark.lineWidth * Double(min(size.width, size.height)))
    }

    /// Draws one mark in a context whose y runs down from the top, in the image's pixels.
    static func draw(_ mark: StillMark, in context: CGContext, size: PixelSize) {
        let width = strokeWidth(mark, in: size)
        let rect = mark.box.pixels(in: size)
        let color = mark.color.cgColor
        let point = { (p: NormalizedPoint) in CGPoint(x: p.x * Double(size.width), y: p.y * Double(size.height)) }
        context.saveGState()
        defer { context.restoreGState() }
        context.setStrokeColor(color)
        context.setFillColor(color)
        context.setLineWidth(width)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        switch mark.kind {
        case .arrow:
            guard mark.points.count == 2 else { return }
            drawArrow(from: point(mark.points[0]), to: point(mark.points[1]), width: width, in: context)
        case .box:
            let inset = rect.insetBy(dx: width / 2, dy: width / 2)
            guard inset.width > 0, inset.height > 0 else { return }
            context.addPath(CGPath(roundedRect: inset, cornerWidth: width, cornerHeight: width, transform: nil))
            context.strokePath()
        case .circle:
            let inset = rect.insetBy(dx: width / 2, dy: width / 2)
            guard inset.width > 0, inset.height > 0 else { return }
            context.strokeEllipse(in: inset)
        case .ink:
            guard let first = mark.points.first else { return }
            context.move(to: point(first))
            for next in mark.points.dropFirst() { context.addLine(to: point(next)) }
            context.strokePath()
        case .highlight:
            context.setFillColor(color.copy(alpha: color.alpha * 0.35) ?? color)
            context.fill(rect)
        case .step:
            context.fillEllipse(in: rect)
            drawText(
                "\(mark.number ?? 1)", fontSize: rect.height * 0.55, color: RGBA(red: 1, green: 1, blue: 1).cgColor,
                centeredIn: rect, in: context)
        case .text:
            drawText(
                mark.text ?? "", fontSize: textFontSize(forBoxHeight: rect.height), color: color, at: rect.origin,
                in: context)
        case .mask:
            break
        }
    }

    static func drawArrow(from tail: CGPoint, to head: CGPoint, width: CGFloat, in context: CGContext) {
        let dx = head.x - tail.x
        let dy = head.y - tail.y
        let length = (dx * dx + dy * dy).squareRoot()
        guard length > 0 else { return }
        let headLength = min(max(width * 4, 10), length)
        let ux = dx / length
        let uy = dy / length
        let base = CGPoint(x: head.x - ux * headLength, y: head.y - uy * headLength)
        context.move(to: tail)
        context.addLine(to: base)
        context.strokePath()
        let half = headLength * 0.6
        context.move(to: head)
        context.addLine(to: CGPoint(x: base.x - uy * half, y: base.y + ux * half))
        context.addLine(to: CGPoint(x: base.x + uy * half, y: base.y - ux * half))
        context.closePath()
        context.fillPath()
    }

    /// A text mark's font size: its box is one line tall.
    static func textFontSize(forBoxHeight height: CGFloat) -> CGFloat { height / 1.25 }

    static func line(_ text: String, fontSize: CGFloat, color: CGColor) -> CTLine {
        let font =
            CTFontCreateUIFontForLanguage(.emphasizedSystem, fontSize, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    /// The width in pixels of `text` set at `fontSize`, for sizing a text mark's box.
    public static func textWidth(_ text: String, fontSize: CGFloat) -> CGFloat {
        CTLineGetTypographicBounds(
            line(text, fontSize: fontSize, color: RGBA(red: 0, green: 0, blue: 0).cgColor), nil, nil, nil)
    }

    static func drawText(_ text: String, fontSize: CGFloat, color: CGColor, at origin: CGPoint, in context: CGContext) {
        guard fontSize > 0 else { return }
        let line = line(text, fontSize: fontSize, color: color)
        var ascent: CGFloat = 0
        CTLineGetTypographicBounds(line, &ascent, nil, nil)
        context.saveGState()
        // Glyphs are drawn y-up; undo the context's flip for them.
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.setShadow(
            offset: .zero, blur: fontSize * 0.15, color: RGBA(red: 0, green: 0, blue: 0, alpha: 0.5).cgColor)
        context.textPosition = CGPoint(x: origin.x, y: origin.y + ascent + fontSize * 0.1)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    static func drawText(
        _ text: String, fontSize: CGFloat, color: CGColor, centeredIn rect: CGRect, in context: CGContext
    ) {
        let line = line(text, fontSize: fontSize, color: color)
        // The text position is not part of the saved graphics state, so measure from a known origin.
        context.textMatrix = .identity
        context.textPosition = .zero
        let bounds = CTLineGetImageBounds(line, context)
        context.saveGState()
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: rect.midX - bounds.midX, y: rect.midY + bounds.midY)
        CTLineDraw(line, context)
        context.restoreGState()
    }
}

public enum RedactionError: LocalizedError, Equatable {
    case cannotOpen(URL)

    public var errorDescription: String? {
        switch self {
        case .cannotOpen(let url): "Lucid could not open \(url.lastPathComponent)."
        }
    }
}

extension RGBA8 {
    /// The same colour, lighter or darker by `delta` on each channel, kept within its premultiplied alpha.
    func shifted(by delta: Int) -> RGBA8 {
        let limit = Int(a)
        let shift = { (value: UInt8) in UInt8(Swift.min(limit, Swift.max(0, Int(value) + delta))) }
        return RGBA8(r: shift(r), g: shift(g), b: shift(b), a: a)
    }
}

/// A small deterministic generator, so a pixelate mask looks the same each time it is drawn.
struct SplitMix64 {
    private var state: UInt64

    init(seed id: UUID) {
        let bytes = withUnsafeBytes(of: id.uuid) { Array($0) }
        state = bytes.reduce(0) { ($0 << 8 | UInt64($1)) ^ ($0 >> 56) }
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
