import CoreGraphics
import Foundation

/// How a zoom eases in at its start and back out at its end.
public enum ZoomEasing: String, Codable, CaseIterable, Sendable {
    /// Slow at both ends of the move.
    case smooth
    /// At one pace through the move.
    case linear
    /// No move: the zoom jumps in and out.
    case instant

    /// How far a move is at `share` of its length, both from 0 to 1.
    func apply(_ share: Double) -> Double {
        let p = min(max(share, 0), 1)
        switch self {
        case .smooth: return p * p * p * (p * (p * 6 - 15) + 10)
        case .linear: return p
        case .instant: return p > 0 ? 1 : 0
        }
    }

    public var title: String {
        switch self {
        case .smooth: "Smooth"
        case .linear: "Linear"
        case .instant: "Instant"
        }
    }
}

/// A span of recording time shown closer: the picture enlarged `level` times around `focus`, or around the pointer
/// when it follows the cursor, easing in at the start and out at the end.
public struct ZoomSegment: Codable, Hashable, Sendable, Identifiable {
    /// The zoom levels a segment may have.
    public static let levels = 1.25...4.0
    /// Seconds a zoom takes to ease in, and again to ease out; a shorter segment takes half its length for each.
    public static let ramp = 0.6
    /// The shortest zoom the studio keeps.
    public static let shortest = 0.5

    public var id: UUID
    /// The recording time it covers.
    public var span: TimeSpan
    /// How many times the picture is enlarged once the zoom has eased in.
    public var level: Double
    /// The point of the recorded picture it zooms on, in fractions of the picture.
    public var focus: NormalizedPoint
    public var easing: ZoomEasing
    /// Whether it zooms on the pointer as it moves, instead of on `focus`.
    public var followsCursor: Bool

    public init(
        id: UUID = UUID(), span: TimeSpan, level: Double = 2, focus: NormalizedPoint, easing: ZoomEasing = .smooth,
        followsCursor: Bool = false
    ) {
        self.id = id
        self.span = span
        self.level = level
        self.focus = focus
        self.easing = easing
        self.followsCursor = followsCursor
    }

    /// How far the zoom has eased in at recording time `time`: 0 outside it, 1 once it is at its level.
    public func progress(at time: Double) -> Double {
        guard time >= span.start, time < span.end else { return 0 }
        let ramp = min(Self.ramp, span.length / 2)
        guard ramp > 0 else { return 1 }
        return easing.apply(min((time - span.start) / ramp, (span.end - time) / ramp, 1))
    }

    enum CodingKeys: String, CodingKey { case id, start, end, level, focus, easing, followsCursor }

    public init(from decoder: Decoder) throws {
        span = try TimeSpan(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        level = try container.decode(Double.self, forKey: .level)
        guard Self.levels.contains(level) else {
            throw DecodingError.dataCorruptedError(
                forKey: .level, in: container, debugDescription: "a zoom enlarges from 1.25 to 4 times")
        }
        focus = try container.decode(NormalizedPoint.self, forKey: .focus)
        easing = try container.decode(ZoomEasing.self, forKey: .easing)
        followsCursor = try container.decode(Bool.self, forKey: .followsCursor)
    }

    public func encode(to encoder: Encoder) throws {
        try span.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(level, forKey: .level)
        try container.encode(focus, forKey: .focus)
        try container.encode(easing, forKey: .easing)
        try container.encode(followsCursor, forKey: .followsCursor)
    }
}

/// How the pointer is drawn over the output: recordings never capture it, so Lucid draws its own from cursor.json.
public struct CursorStyle: Codable, Hashable, Sendable {
    /// Whether the pointer is drawn at all.
    public var shown: Bool
    /// Whether its path is smoothed; off, it is drawn where it was at each moment.
    public var smoothed: Bool

    public init(shown: Bool = true, smoothed: Bool = true) {
        self.shown = shown
        self.smoothed = smoothed
    }

    public static let standard = CursorStyle()
}

/// Which part of the recorded picture the output shows at each recording moment: the crop, and inside it the zoom
/// of the moment. The part shown always has the picture's shape, so the output keeps the recording's size and a
/// point of the picture moves by one scale on both axes.
public struct StudioFraming: Sendable {
    /// The whole picture.
    public static let whole = NormalizedRect(x: 0, y: 0, width: 1, height: 1)

    public let crop: NormalizedRect
    public let zooms: [ZoomSegment]
    /// The pointer's slow path, which a zoom that follows the cursor zooms on.
    public let follow: SmoothCursor?

    public init(edit: StudioEdit, follow: SmoothCursor?) {
        crop = edit.crop ?? Self.whole
        zooms = edit.zooms
        self.follow = follow
    }

    /// True when every moment shows the whole picture.
    public var showsWholePicture: Bool { crop == Self.whole && zooms.isEmpty }

    /// The part of the recorded picture shown at recording time `time`, in fractions of the picture.
    public func visible(at time: Double) -> NormalizedRect {
        var size = 1.0
        var center = NormalizedPoint(x: 0.5, y: 0.5)
        if let zoom = zooms.first(where: { $0.span.start <= time && time < $0.span.end }) {
            size = 1 / (1 + (zoom.level - 1) * zoom.progress(at: time))
            let focus = zoom.followsCursor ? follow?.position(at: time) ?? zoom.focus : zoom.focus
            center = NormalizedPoint(x: (focus.x - crop.x) / crop.width, y: (focus.y - crop.y) / crop.height)
        }
        // Kept inside the crop, so the output never shows past the picture's edge.
        let x = min(max(center.x - size / 2, 0), 1 - size)
        let y = min(max(center.y - size / 2, 0), 1 - size)
        return NormalizedRect(
            x: crop.x + x * crop.width, y: crop.y + y * crop.height, width: size * crop.width,
            height: size * crop.height)
    }

    /// Where point `point` of the recorded picture lands in an output `width` by `height` pixels at recording time
    /// `time`, y down from the top.
    public func output(_ point: NormalizedPoint, at time: Double, width: Double, height: Double) -> CGPoint {
        let shown = visible(at: time)
        return CGPoint(
            x: (point.x - shown.x) / shown.width * width, y: (point.y - shown.y) / shown.height * height)
    }

    /// The point of the recorded picture shown at `point`, in fractions of the output, at recording time `time`.
    public func source(ofOutput point: NormalizedPoint, at time: Double) -> NormalizedPoint {
        let shown = visible(at: time)
        return NormalizedPoint(x: shown.x + point.x * shown.width, y: shown.y + point.y * shown.height)
    }

    /// A rectangle of the output at recording time `time` as a rectangle of the recorded picture.
    public func source(ofOutput rect: NormalizedRect, at time: Double) -> NormalizedRect {
        let shown = visible(at: time)
        return NormalizedRect(
            x: shown.x + rect.x * shown.width, y: shown.y + rect.y * shown.height, width: rect.width * shown.width,
            height: rect.height * shown.height)
    }
}
