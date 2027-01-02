import CoreGraphics
import Foundation

/// An image's pixels as 8-bit sRGB, premultiplied RGBA, with row 0 at the top.
public struct PixelBuffer: Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var bytes: [UInt8]

    public init(width: Int, height: Int, bytes: [UInt8]) {
        precondition(bytes.count == width * height * 4)
        self.width = width
        self.height = height
        self.bytes = bytes
    }

    /// Draws `image` into an sRGB bitmap, so every screenshot is read in the same colour space.
    public init?(_ image: CGImage) {
        let width = image.width
        let height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard
                let context = CGContext(
                    data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: StillRenderer.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        self.init(width: width, height: height, bytes: bytes)
    }

    public func pixel(x: Int, y: Int) -> RGBA8 {
        let i = (y * width + x) * 4
        return RGBA8(r: bytes[i], g: bytes[i + 1], b: bytes[i + 2], a: bytes[i + 3])
    }
}

/// One premultiplied 8-bit pixel.
public struct RGBA8: Equatable, Hashable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8
    public var a: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    /// True when every channel is within `tolerance` of `other`'s.
    func matches(_ other: RGBA8, tolerance: Int) -> Bool {
        abs(Int(r) - Int(other.r)) <= tolerance && abs(Int(g) - Int(other.g)) <= tolerance
            && abs(Int(b) - Int(other.b)) <= tolerance && abs(Int(a) - Int(other.a)) <= tolerance
    }

    var rgba: RGBA {
        // Un-premultiply for drawing; a transparent pixel has no colour.
        guard a > 0 else { return RGBA(red: 0, green: 0, blue: 0, alpha: 0) }
        let alpha = Double(a) / 255
        return RGBA(
            red: Double(r) / 255 / alpha, green: Double(g) / 255 / alpha, blue: Double(b) / 255 / alpha, alpha: alpha)
    }
}

/// A rectangle in whole pixels, with y counted down from the top row.
public struct PixelRect: Equatable, Hashable, Sendable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var size: PixelSize { PixelSize(width: width, height: height) }
}

/// Where the content sits on the canvas.
public struct StillLayout: Equatable, Sendable {
    /// The output size.
    public var canvas: PixelSize
    /// The card (the screenshot, after balancing) on the canvas, y down from the top, in pixels.
    public var content: CGRect
    /// How much the card is resized: 1 for the ratio presets, which keep every pixel.
    public var scale: CGFloat
    /// The padding the canvas was built from, which also sizes the shadow.
    public var padding: Int
}

/// The rules behind one-step balanced composition, kept apart from drawing so they can be checked exhaustively.
public enum StillComposition {
    /// Two pixels closer than this in every channel count as the same border colour, which absorbs
    /// compression noise without eating faint content.
    public static let borderTolerance = 6

    /// The smallest rectangle holding every pixel that differs from the border colour, which is the colour of the
    /// top-left pixel. Rows and columns made only of that colour are trimmed from each edge.
    /// Returns nil when there is nothing to trim against: the whole image is that colour.
    public static func contentBounds(of pixels: PixelBuffer, tolerance: Int = borderTolerance) -> (
        rect: PixelRect, border: RGBA8
    )? {
        guard pixels.width > 0, pixels.height > 0 else { return nil }
        let border = pixels.pixel(x: 0, y: 0)
        func rowIsBorder(_ y: Int) -> Bool {
            (0..<pixels.width).allSatisfy { pixels.pixel(x: $0, y: y).matches(border, tolerance: tolerance) }
        }
        func columnIsBorder(_ x: Int, rows: Range<Int>) -> Bool {
            rows.allSatisfy { pixels.pixel(x: x, y: $0).matches(border, tolerance: tolerance) }
        }
        var top = 0
        while top < pixels.height, rowIsBorder(top) { top += 1 }
        guard top < pixels.height else { return nil }
        var bottom = pixels.height
        while bottom > top, rowIsBorder(bottom - 1) { bottom -= 1 }
        var left = 0
        while left < pixels.width, columnIsBorder(left, rows: top..<bottom) { left += 1 }
        var right = pixels.width
        while right > left, columnIsBorder(right - 1, rows: top..<bottom) { right -= 1 }
        return (PixelRect(x: left, y: top, width: right - left, height: bottom - top), border)
    }

    /// The even margin of border colour put back around trimmed content: 5% of its longer side, at least 8 px.
    public static func inset(for content: PixelSize) -> Int {
        max(8, Int((Double(max(content.width, content.height)) * 0.05).rounded()))
    }

    /// The padding between the card and the canvas edge, from the card's size: 12% of the geometric mean of its
    /// sides, so a wide strip and a tall page both get margins that look even, and at least 16 px.
    public static func padding(for content: PixelSize) -> Int {
        let mean = (Double(content.width) * Double(content.height)).squareRoot()
        return max(16, Int((mean * 0.12).rounded()))
    }

    /// Places a card of `content` pixels on the canvas the aspect preset asks for, centred.
    ///
    /// Auto and the ratio presets grow the canvas around the card's own pixels, so nothing is resampled.
    /// Social presets give a canvas of their exact size and fit the card inside its padding.
    public static func layout(content: PixelSize, aspect: AspectPreset) -> StillLayout {
        let width = max(content.width, 1)
        let height = max(content.height, 1)
        if let fixed = aspect.fixedSize {
            let padding = padding(for: fixed)
            let available = CGSize(width: fixed.width - 2 * padding, height: fixed.height - 2 * padding)
            let scale = min(available.width / CGFloat(width), available.height / CGFloat(height))
            let size = CGSize(width: CGFloat(width) * scale, height: CGFloat(height) * scale)
            let origin = CGPoint(
                x: (CGFloat(fixed.width) - size.width) / 2, y: (CGFloat(fixed.height) - size.height) / 2)
            return StillLayout(
                canvas: fixed, content: CGRect(origin: origin, size: size), scale: scale, padding: padding)
        }
        let padding = padding(for: PixelSize(width: width, height: height))
        var canvasWidth = width + 2 * padding
        var canvasHeight = height + 2 * padding
        if let ratio = aspect.ratio {
            // Widen or heighten the padded canvas, never shrink it, until it has the preset's ratio.
            if canvasWidth * ratio.height < canvasHeight * ratio.width {
                canvasWidth = Int((Double(canvasHeight * ratio.width) / Double(ratio.height)).rounded(.up))
            } else {
                canvasHeight = Int((Double(canvasWidth * ratio.height) / Double(ratio.width)).rounded(.up))
            }
        }
        // Whole-pixel origin, so the screenshot's pixels land on the canvas's pixels.
        let origin = CGPoint(x: (canvasWidth - width) / 2, y: (canvasHeight - height) / 2)
        return StillLayout(
            canvas: PixelSize(width: canvasWidth, height: canvasHeight),
            content: CGRect(origin: origin, size: CGSize(width: width, height: height)),
            scale: 1,
            padding: padding
        )
    }
}
