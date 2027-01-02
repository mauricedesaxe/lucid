import CoreGraphics
import Foundation

/// How an edit frames and decorates each output frame: the crop and zooms, and the pointer. Export and the studio's
/// player draw frames through it, so they show the same picture.
public struct StudioFrames: Sendable {
    public let framing: StudioFraming
    public let cursor: CursorLayer?

    /// The frames of `edit` on a recording `duration` seconds long whose pointer track is `track`.
    public init(edit: StudioEdit, track: CursorTrack?, duration: Double) {
        self.init(edit: edit, paths: track.map { CursorPaths(track: $0, duration: duration) })
    }

    /// The frames of `edit` with the pointer paths of its recording, already worked out.
    public init(edit: StudioEdit, paths: CursorPaths?) {
        framing = StudioFraming(edit: edit, follow: paths?.follow)
        cursor = paths?.layer(edit.cursor)
    }

    public init(framing: StudioFraming, cursor: CursorLayer?) {
        self.framing = framing
        self.cursor = cursor
    }

    /// True when the output moves between the recording's own frames, as a zoom easing or a drawn pointer does, so
    /// a frame held on screen must be drawn again as it moves.
    public var moves: Bool { !framing.zooms.isEmpty || cursor != nil }

    /// True when the frame at recording time `later` looks different from the one at `earlier` in an output `width`
    /// by `height` pixels: the picture moved or scaled, or the pointer moved, by half a pixel or more, or a click ring
    /// shows at either time.
    public func differ(_ earlier: Double, _ later: Double, width: Double, height: Double) -> Bool {
        if cursor?.press(at: earlier) != nil || cursor?.press(at: later) != nil { return true }
        var points = [NormalizedPoint(x: 0, y: 0), NormalizedPoint(x: 1, y: 1)]
        if let path = cursor?.path {
            points.append(path.position(at: earlier))
        }
        for (index, point) in points.enumerated() {
            let other = index == 2 ? cursor?.path.position(at: later) ?? point : point
            let a = framing.output(point, at: earlier, width: width, height: height)
            let b = framing.output(other, at: later, width: width, height: height)
            if abs(a.x - b.x) >= 0.5 || abs(a.y - b.y) >= 0.5 { return true }
        }
        return false
    }

    /// True when a frame is the recorded picture with its marks and nothing else.
    public var isPlain: Bool { framing.showsWholePicture && cursor == nil }
}

/// Draws one output frame: the recorded picture with its masks burned in at the recording's own resolution, then
/// the part the framing shows scaled to the output, then the other marks and the pointer drawn at the output's
/// resolution, moved and scaled with the picture.
public enum StudioFrameRenderer {
    /// `source`, a frame of the recording, as the output shows it at recording time `time` in an output `size`
    /// pixels big, with `marks` on it.
    public static func render(
        _ source: CGImage, at time: Double, marks: [StillMark], frames: StudioFrames, size: PixelSize
    ) -> RedactedImage? {
        let sourceSize = PixelSize(width: source.width, height: source.height)
        if frames.isPlain, size == sourceSize {
            return StillMarkRenderer.burn(marks, into: source)
        }
        // Masks go into the recording's own pixels first, so nothing they hide is ever scaled into the output.
        guard let masked = StillMarkRenderer.burn(marks.filter { $0.kind == .mask }, into: source) else { return nil }
        return masked.derived { image in
            draw(image, at: time, marks: marks.filter { $0.kind != .mask }, frames: frames, size: size)
        }
    }

    private static func draw(
        _ image: CGImage, at time: Double, marks: [StillMark], frames: StudioFrames, size: PixelSize
    ) -> CGImage? {
        guard
            let context = CGContext(
                data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: StillRenderer.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let width = Double(size.width), height = Double(size.height)
        let shown = frames.framing.visible(at: time)
        context.interpolationQuality = .high
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // The whole picture drawn so that the part shown fills the output; the context's y runs up here.
        context.draw(
            image,
            in: CGRect(
                x: -shown.x / shown.width * width, y: -(1 - shown.maxY) / shown.height * height,
                width: width / shown.width, height: height / shown.height))
        // From here on, y runs down and one unit is one pixel of the recorded picture, as marks are drawn.
        let pictureSize = PixelSize(width: image.width, height: image.height)
        context.translateBy(x: 0, y: height)
        context.scaleBy(x: 1, y: -1)
        context.concatenate(
            CGAffineTransform(
                a: width / (shown.width * Double(image.width)), b: 0, c: 0,
                d: height / (shown.height * Double(image.height)), tx: -shown.x / shown.width * width,
                ty: -shown.y / shown.height * height))
        for mark in marks {
            StillMarkRenderer.draw(mark, in: context, size: pictureSize)
        }
        if let cursor = frames.cursor {
            drawPointer(cursor, at: time, in: context, picture: pictureSize)
        }
        return context.makeImage()
    }

    /// The pointer's outline in screen points, its tip at the origin and y down, as macOS draws its arrow.
    static func arrow() -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: [
            CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 17.2), CGPoint(x: 4.1, y: 13.3), CGPoint(x: 6.9, y: 19.8),
            CGPoint(x: 9.7, y: 18.6), CGPoint(x: 7.0, y: 12.3), CGPoint(x: 12.6, y: 12.3),
        ])
        path.closeSubpath()
        return path
    }

    /// Draws the pointer, and a ring around a press just made, in a context that draws in the picture's pixels.
    static func drawPointer(_ cursor: CursorLayer, at time: Double, in context: CGContext, picture: PixelSize) {
        let point = cursor.path.position(at: time)
        guard (-0.05...1.05).contains(point.x), (-0.05...1.05).contains(point.y) else { return }
        // Pixels of the recorded picture per screen point, so the pointer has its on-screen size in the recording.
        let scale = Double(picture.width) / max(1, cursor.path.pictureWidth(at: time))
        context.saveGState()
        defer { context.restoreGState() }
        if let press = cursor.press(at: time) {
            let center = CGPoint(x: press.point.x * Double(picture.width), y: press.point.y * Double(picture.height))
            let radius = (8 + 16 * press.share) * scale
            context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.85 * (1 - press.share)))
            context.setLineWidth(3 * scale)
            context.strokeEllipse(
                in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        }
        context.translateBy(x: point.x * Double(picture.width), y: point.y * Double(picture.height))
        context.scaleBy(x: scale, y: scale)
        context.setShadow(offset: CGSize(width: 0, height: 1.5), blur: 3, color: CGColor(gray: 0, alpha: 0.45))
        let arrow = arrow()
        context.addPath(arrow)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.setLineJoin(.round)
        context.setLineWidth(2.4)
        context.setStrokeColor(CGColor(gray: 1, alpha: 1))
        context.drawPath(using: .fillStroke)
        context.setShadow(offset: .zero, blur: 0, color: nil)
        context.addPath(arrow)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fillPath()
    }
}
