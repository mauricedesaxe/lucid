import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A screenshot styled for sharing, with the density to save it at.
public struct StyledStill: @unchecked Sendable {
    public var image: CGImage
    /// Pixels per point, for the PNG's resolution: the screenshot's own for the ratio presets, 1 for social sizes.
    public var scale: CGFloat
    public var layout: StillLayout
    /// The screenshot pixel under the card's top-left pixel; negative where balancing added a margin.
    public var cardOrigin: CGPoint = .zero

    /// The screenshot pixel under a canvas pixel, both with y counted down from the top.
    public func sourcePoint(forCanvas point: CGPoint) -> CGPoint {
        CGPoint(
            x: (point.x - layout.content.minX) / layout.scale + cardOrigin.x,
            y: (point.y - layout.content.minY) / layout.scale + cardOrigin.y
        )
    }

    /// The screenshot pixels the card shows, y down from the top.
    public var cardSourceRect: CGRect {
        CGRect(
            origin: cardOrigin,
            size: CGSize(width: layout.content.width / layout.scale, height: layout.content.height / layout.scale))
    }

    /// The canvas pixel over a screenshot pixel.
    public func canvasPoint(forSource point: CGPoint) -> CGPoint {
        CGPoint(
            x: (point.x - cardOrigin.x) * layout.scale + layout.content.minX,
            y: (point.y - cardOrigin.y) * layout.scale + layout.content.minY
        )
    }
}

/// How balancing trims a screenshot: the content kept, the margin put back around it and its colour.
public struct BalanceCrop: Equatable, Sendable {
    public var bounds: PixelRect
    public var inset: Int
    public var border: RGBA8

    /// The screenshot pixel under the balanced card's top-left pixel.
    public var cardOrigin: CGPoint { CGPoint(x: bounds.x - inset, y: bounds.y - inset) }

    /// The screenshot pixels the balanced card shows, margin included; it can reach past the screenshot's edges.
    public var sourceRect: CGRect {
        CGRect(
            x: bounds.x - inset, y: bounds.y - inset, width: bounds.width + 2 * inset, height: bounds.height + 2 * inset
        )
    }
}

/// Draws a screenshot on its background, off-screen, with Core Graphics and Core Image only.
public enum StillRenderer {
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    /// One Core Image context for every render; it is safe to share across threads and costly to create.
    static let ciContext = CIContext(options: [
        .workingColorSpace: colorSpace, .outputColorSpace: colorSpace, .cacheIntermediates: false,
    ])

    /// Styles `source`, a screenshot taken at `scale` pixels per point, with `marks` burned in first.
    /// `wallpaper` is used only by the wallpaper background; without one it falls back to the first gradient.
    public static func render(
        _ source: CGImage, marks: [StillMark] = [], scale: CGFloat, style: StillStyle, wallpaper: CGImage? = nil
    ) -> StyledStill? {
        guard let redacted = StillMarkRenderer.burn(marks, into: source) else { return nil }
        let crop = style.balance ? balanceCrop(source) : nil
        guard let card = balanced(redacted, crop: crop) else { return nil }
        return render(
            card: card, cardOrigin: crop?.cardOrigin ?? .zero, scale: scale, style: style, wallpaper: wallpaper)
    }

    /// Styles a card that is already redacted and balanced, or the redacted screenshot itself when balance is off,
    /// so the editor can reuse them while other controls change.
    static func render(
        card redacted: RedactedImage, cardOrigin: CGPoint, scale: CGFloat, style rawStyle: StillStyle,
        wallpaper: CGImage?
    ) -> StyledStill? {
        let card = redacted.image
        let style = rawStyle.clamped
        let layout = StillComposition.layout(
            content: PixelSize(width: card.width, height: card.height), aspect: style.aspect)
        let canvas = layout.canvas
        guard
            let context = CGContext(
                data: nil, width: canvas.width, height: canvas.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else { return nil }
        context.interpolationQuality = .high
        let bounds = CGRect(x: 0, y: 0, width: canvas.width, height: canvas.height)

        drawBackground(style.background, wallpaper: wallpaper, in: context, bounds: bounds)

        // Core Graphics counts y up from the bottom; the layout counts it down from the top.
        let rect = CGRect(
            x: layout.content.minX, y: CGFloat(canvas.height) - layout.content.maxY,
            width: layout.content.width, height: layout.content.height
        )
        let radius = min(style.cornerRadius * scale * layout.scale, min(rect.width, rect.height) / 2)
        let clip = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        context.saveGState()
        if style.shadow > 0 {
            // The shadow's reach grows with the padding, so the strongest one still ends inside the canvas.
            let padding = CGFloat(layout.padding)
            let blur = padding * 0.5 * style.shadow
            let offset = padding * 0.12 * style.shadow
            context.setShadow(
                offset: CGSize(width: 0, height: -offset), blur: blur,
                color: RGBA(red: 0, green: 0, blue: 0, alpha: 0.2 + 0.35 * style.shadow).cgColor)
            // Drawn as one layer, so the shadow follows the card's own shape, transparent window corners included.
            context.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        context.addPath(clip)
        context.clip()
        context.draw(card, in: rect)
        if style.shadow > 0 { context.endTransparencyLayer() }
        context.restoreGState()

        guard let image = context.makeImage() else { return nil }
        return StyledStill(
            image: image, scale: style.aspect.fixedSize == nil ? scale : 1, layout: layout, cardOrigin: cardOrigin)
    }

    /// Trims the screenshot's empty borders and gives the content even margins of the same colour.
    /// Returns the screenshot unchanged when it has nothing to trim against or no edge to trim, such as a display
    /// capture, so only a real empty border is ever replaced by a margin.
    public static func balanced(_ source: CGImage) -> CGImage? {
        guard let crop = balanceCrop(source) else { return source }
        return cropped(source, crop: crop)
    }

    /// How balancing trims `source`, or nil when it leaves it as it is. Judged on the screenshot alone, so marks
    /// never move the card.
    public static func balanceCrop(_ source: CGImage) -> BalanceCrop? {
        guard let pixels = PixelBuffer(source) else { return nil }
        guard
            let (bounds, border) = StillComposition.contentBounds(of: pixels), border.a == 255,
            bounds != PixelRect(x: 0, y: 0, width: pixels.width, height: pixels.height)
        else { return nil }
        return BalanceCrop(bounds: bounds, inset: StillComposition.inset(for: bounds.size), border: border)
    }

    /// The redacted screenshot trimmed as `crop` says, or as it is when `crop` is nil.
    static func balanced(_ image: RedactedImage, crop: BalanceCrop?) -> RedactedImage? {
        guard let crop else { return image }
        return image.derived { cropped($0, crop: crop) }
    }

    /// The content plus as much of its margin as the image has, over the border colour, so marks drawn in the
    /// margin stay in the card.
    static func cropped(_ source: CGImage, crop: BalanceCrop) -> CGImage? {
        let bounds = crop.bounds
        let inset = crop.inset
        let size = PixelSize(width: bounds.width + 2 * inset, height: bounds.height + 2 * inset)
        let card = crop.sourceRect
        let kept = card.intersection(CGRect(x: 0, y: 0, width: source.width, height: source.height))
        guard
            !kept.isEmpty,
            let trimmed = source.cropping(to: kept),
            let context = CGContext(
                data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else { return nil }
        context.setFillColor(crop.border.rgba.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: size.width, height: size.height))
        // Core Graphics counts y up from the bottom of the card.
        context.draw(
            trimmed,
            in: CGRect(x: kept.minX - card.minX, y: card.maxY - kept.maxY, width: kept.width, height: kept.height))
        return context.makeImage()
    }

    static func drawBackground(
        _ background: StillBackground, wallpaper: CGImage?, in context: CGContext, bounds: CGRect
    ) {
        switch background {
        case .transparent:
            context.clear(bounds)
        case .solid(let color):
            context.setFillColor(color.cgColor)
            context.fill(bounds)
        case .gradient(let preset):
            drawGradient(preset, in: context, bounds: bounds)
        case .wallpaper:
            if let wallpaper, let blurred = blurredFill(wallpaper, size: bounds.size) {
                context.draw(blurred, in: bounds)
            } else {
                drawGradient(GradientPreset.allCases[0], in: context, bounds: bounds)
            }
        }
    }

    static func drawGradient(_ preset: GradientPreset, in context: CGContext, bounds: CGRect) {
        let colors = preset.colors
        let gradient = CGGradient(
            colorsSpace: colorSpace, colors: [colors.start.cgColor, colors.end.cgColor] as CFArray, locations: [0, 1])!
        context.drawLinearGradient(
            gradient, start: CGPoint(x: bounds.minX, y: bounds.maxY), end: CGPoint(x: bounds.maxX, y: bounds.minY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    /// The wallpaper scaled to fill `size`, centred, and blurred by 3% of the canvas's longer side.
    static func blurredFill(_ wallpaper: CGImage, size: CGSize) -> CGImage? {
        let input = CIImage(cgImage: wallpaper)
        let fill = max(size.width / input.extent.width, size.height / input.extent.height)
        let scaled = input.transformed(by: CGAffineTransform(scaleX: fill, y: fill))
        let dx = (scaled.extent.width - size.width) / 2
        let dy = (scaled.extent.height - size.height) / 2
        let placed = scaled.transformed(
            by: CGAffineTransform(translationX: -scaled.extent.minX - dx, y: -scaled.extent.minY - dy))
        let radius = max(size.width, size.height) * 0.03
        // Clamping first keeps the blur from fading the edges to transparent.
        let blurred = placed.clampedToExtent().applyingGaussianBlur(sigma: radius)
        return ciContext.createCGImage(
            blurred, from: CGRect(origin: .zero, size: size), format: .RGBA8, colorSpace: colorSpace)
    }

    /// The styled image as PNG bytes, recording its density so it opens at its point size.
    public static func pngData(_ still: StyledStill) -> Data? {
        pngData(still.image, scale: still.scale)
    }

    /// A redacted screenshot as PNG bytes at `scale` pixels per point.
    public static func pngData(_ redacted: RedactedImage, scale: CGFloat) -> Data? {
        pngData(redacted.image, scale: scale)
    }

    static func pngData(_ image: CGImage, scale: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        let dpi = 72 * scale
        CGImageDestinationAddImage(
            destination, image, [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
