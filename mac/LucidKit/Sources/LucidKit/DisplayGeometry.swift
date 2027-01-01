import CoreGraphics

/// One display as AppKit sees it.
public struct DisplayInfo: Equatable, Sendable {
    /// The Core Graphics display ID, which ScreenCaptureKit's `SCDisplay.displayID` matches.
    public var id: CGDirectDisplayID
    /// The display's frame in AppKit global points: origin at the main display's bottom-left, y up.
    public var frame: CGRect
    /// Pixels per point (2 on Retina displays).
    public var scale: CGFloat

    public init(id: CGDirectDisplayID, frame: CGRect, scale: CGFloat) {
        self.id = id
        self.frame = frame
        self.scale = scale
    }

    /// The display's full size in pixels.
    public var pixelSize: PixelSize {
        PixelSize(width: Int((frame.width * scale).rounded()), height: Int((frame.height * scale).rounded()))
    }
}

/// A size in whole pixels.
public struct PixelSize: Equatable, Hashable, Sendable, CustomStringConvertible {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    /// The pixel size of `points` drawn at `scale`, rounded to whole pixels.
    public init(points: CGSize, scale: CGFloat) {
        self.init(width: Int((points.width * scale).rounded()), height: Int((points.height * scale).rounded()))
    }

    public var description: String { "\(width) × \(height)" }
}

/// What ScreenCaptureKit needs to capture part of one display.
public struct RegionCapture: Equatable, Sendable {
    public var displayID: CGDirectDisplayID
    /// The area in the display's own points, origin at its top-left, y down (`SCStreamConfiguration.sourceRect`).
    public var sourceRect: CGRect
    /// The output size, so every pixel of the area is kept at the display's scale.
    public var pixelSize: PixelSize
}

/// The displays attached to this Mac, and conversions between their coordinate spaces.
public struct DisplayLayout: Equatable, Sendable {
    public var displays: [DisplayInfo]

    public init(displays: [DisplayInfo]) {
        self.displays = displays
    }

    /// The height of the main display, whose AppKit frame starts at the origin; both global spaces pivot on it.
    var mainHeight: CGFloat {
        (displays.first { $0.frame.origin == .zero } ?? displays.first)?.frame.height ?? 0
    }

    public func display(id: CGDirectDisplayID) -> DisplayInfo? {
        displays.first { $0.id == id }
    }

    /// The display under an AppKit global point.
    ///
    /// Like `NSMouseInRect` for unflipped views: a display's top edge (y == maxY) belongs to it and its bottom
    /// edge does not, because `NSEvent.mouseLocation` reports y == maxY on a display's top row of pixels.
    public func display(containing point: CGPoint) -> DisplayInfo? {
        displays.first { display in
            let frame = display.frame
            return point.x >= frame.minX && point.x < frame.maxX && point.y > frame.minY && point.y <= frame.maxY
        }
    }

    /// Converts an AppKit global rectangle (y up) to a Core Graphics global one (y down), as window lists use.
    public func coreGraphicsRect(fromAppKit rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: mainHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// Converts a Core Graphics global rectangle (y down) back to AppKit global coordinates (y up).
    public func appKitRect(fromCoreGraphics rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: mainHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// Converts an AppKit global point to Core Graphics global coordinates.
    public func coreGraphicsPoint(fromAppKit point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: mainHeight - point.y)
    }

    /// Converts a selection in AppKit global points into a capture of the display it was drawn on.
    ///
    /// The selection is clipped to that display, then widened to whole pixels so no pixel it touches is lost.
    /// Returns nil when nothing of at least one pixel is left.
    public func regionCapture(of selection: CGRect, on displayID: CGDirectDisplayID) -> RegionCapture? {
        guard let display = display(id: displayID) else { return nil }
        let clipped = selection.standardized.intersection(display.frame)
        guard !clipped.isNull else { return nil }

        // Display-local points with the origin at the top-left, as ScreenCaptureKit expects.
        let local = CGRect(
            x: clipped.minX - display.frame.minX,
            y: display.frame.maxY - clipped.maxY,
            width: clipped.width,
            height: clipped.height
        )
        let scale = display.scale
        let full = display.pixelSize
        let minX = max(0, Int((local.minX * scale).rounded(.down)))
        let minY = max(0, Int((local.minY * scale).rounded(.down)))
        let maxX = min(full.width, Int((local.maxX * scale).rounded(.up)))
        let maxY = min(full.height, Int((local.maxY * scale).rounded(.up)))
        guard maxX > minX, maxY > minY else { return nil }

        return RegionCapture(
            displayID: display.id,
            sourceRect: CGRect(
                x: CGFloat(minX) / scale,
                y: CGFloat(minY) / scale,
                width: CGFloat(maxX - minX) / scale,
                height: CGFloat(maxY - minY) / scale
            ),
            pixelSize: PixelSize(width: maxX - minX, height: maxY - minY)
        )
    }
}
