import CoreGraphics

/// The pixel size Lucid records a source at: its full pixel size, scaled down to fit 4K.
public struct CaptureSize: Codable, Equatable, Sendable {
    public var width: Int
    public var height: Int

    /// The longest side never passes 3840 pixels and the shortest never passes 2160.
    public static let limit = (long: 3840.0, short: 2160.0)

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    /// The size for a source measured in points on a screen with `scale` pixels per point.
    /// Both sides come out even, as the H.264 encoder needs.
    public init(points: CGSize, scale: CGFloat) {
        let pixels = CGSize(width: points.width * scale, height: points.height * scale)
        let long = max(pixels.width, pixels.height)
        let short = min(pixels.width, pixels.height)
        let factor = min(1, Self.limit.long / long, Self.limit.short / short)
        func even(_ value: CGFloat) -> Int { max(2, Int((value * factor).rounded(.down)) & ~1) }
        self.init(width: even(pixels.width), height: even(pixels.height))
    }
}
