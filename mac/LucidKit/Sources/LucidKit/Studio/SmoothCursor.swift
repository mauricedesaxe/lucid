import Foundation

extension CursorTrack {
    /// The track saved in a recording's folder; nil when there is none or it cannot be read, as for a camera-only
    /// recording. The pointer is then not drawn and zooms cannot follow it.
    public static func read(in folder: URL) -> CursorTrack? {
        guard let data = try? Data(contentsOf: folder.appending(path: RecordingPackager.cursorFile)) else {
            return nil
        }
        return try? JSONDecoder().decode(CursorTrack.self, from: data)
    }

    /// Where the recorded picture sat on screen at recording time `time`.
    func source(at time: Double) -> SourceFrame? {
        sources.last { $0.t <= time } ?? sources.first
    }

    /// A screen point at recording time `time` as a fraction of the recorded picture; nil without a picture.
    func picturePoint(x: Double, y: Double, at time: Double) -> NormalizedPoint? {
        guard let source = source(at: time), source.width > 0, source.height > 0 else { return nil }
        return NormalizedPoint(x: (x - source.x) / source.width, y: (y - source.y) / source.height)
    }

    /// Presses of a mouse button, in recording time order.
    var presses: [Click] { clicks.filter { $0.phase == .down }.sorted { $0.t < $1.t } }
}

/// The pointer's path over the recorded picture, smoothed: its positions read at a fixed step and each averaged with
/// its neighbours on both sides, so the path does not lag behind the recording. At each press the path is pulled back
/// onto the point pressed, so the drawn pointer is on what was clicked when it is clicked.
public struct SmoothCursor: Sendable, Equatable {
    /// Seconds between the path's points.
    static let step = 1.0 / 240
    /// How widely each point is averaged, in seconds, for the drawn pointer and for a zoom following it.
    public static let drawn = 0.05
    public static let camera = 0.45
    /// Seconds either side of a press over which the path is pulled onto the pressed point.
    static let pressPull = 0.15

    let start: Double
    let points: [NormalizedPoint]
    /// The recorded picture's width in screen points at each path point, to size the pointer.
    let pictureWidths: [Double]

    /// The smoothed path of `track` over `duration` seconds, averaged over `width` seconds; with `width` 0 the
    /// pointer as it was. Nil when the track never moves the pointer over a picture.
    public init?(track: CursorTrack, duration: Double, width: Double) {
        let moves = track.moves.sorted { $0.t < $1.t }
        guard let first = moves.first, duration > 0 else { return nil }
        let count = Int((duration / Self.step).rounded(.up)) + 1
        var raw: [NormalizedPoint] = []
        var widths: [Double] = []
        raw.reserveCapacity(count)
        let sources = track.sources.sorted { $0.t < $1.t }
        var next = 0, nextSource = 0
        var held = first
        var source = sources.first
        for index in 0..<count {
            let time = Double(index) * Self.step
            while next < moves.count, moves[next].t <= time {
                held = moves[next]
                next += 1
            }
            while nextSource < sources.count, sources[nextSource].t <= time {
                source = sources[nextSource]
                nextSource += 1
            }
            guard let source, source.width > 0, source.height > 0 else { return nil }
            raw.append(NormalizedPoint(x: (held.x - source.x) / source.width, y: (held.y - source.y) / source.height))
            widths.append(source.width)
        }
        var smooth = Self.average(raw, width: width)
        if width > 0 {
            Self.pull(&smooth, onto: track)
        }
        start = 0
        points = smooth
        pictureWidths = widths
    }

    /// `points` each averaged with its neighbours over about `width` seconds either way: three running averages in
    /// a row, which weigh neighbours by a bell curve and take the same time however wide it is.
    static func average(_ points: [NormalizedPoint], width: Double) -> [NormalizedPoint] {
        // Three boxes of r points each side spread like a bell curve whose standard deviation is about r points.
        let radius = Int((width / step).rounded())
        guard radius >= 1, points.count > 1 else { return points }
        var xs = points.map(\.x), ys = points.map(\.y)
        for _ in 0..<3 {
            xs = box(xs, radius: radius)
            ys = box(ys, radius: radius)
        }
        return zip(xs, ys).map { NormalizedPoint(x: $0, y: $1) }
    }

    /// Each value averaged with `radius` values either side; the ends repeat the first and last values, so the path
    /// does not drift toward the middle there.
    static func box(_ values: [Double], radius: Int) -> [Double] {
        let last = values.count - 1
        let value = { (index: Int) in values[min(max(index, 0), last)] }
        var sum = (-radius...radius).reduce(0.0) { $0 + value($1) }
        let count = Double(2 * radius + 1)
        var out = [Double](repeating: 0, count: values.count)
        for index in values.indices {
            out[index] = sum / count
            sum += value(index + radius + 1) - value(index - radius)
        }
        return out
    }

    /// Pulls the path onto each pressed point, fully at the press and less further from it.
    static func pull(_ points: inout [NormalizedPoint], onto track: CursorTrack) {
        let reach = Int(pressPull / step)
        for press in track.presses {
            guard let target = track.picturePoint(x: press.x, y: press.y, at: press.t) else { continue }
            let center = Int((press.t / step).rounded())
            for index in max(0, center - reach)...max(0, min(points.count - 1, center + reach))
            where points.indices.contains(index) {
                let distance = abs(Double(index) * step - press.t) / pressPull
                let weight = max(0, 1 - distance * distance)
                points[index].x += (target.x - points[index].x) * weight
                points[index].y += (target.y - points[index].y) * weight
            }
        }
    }

    /// The pointer at recording time `time`, as a fraction of the recorded picture; outside 0 to 1 when it is off
    /// the picture.
    public func position(at time: Double) -> NormalizedPoint {
        let place = min(max((time - start) / Self.step, 0), Double(points.count - 1))
        let index = Int(place.rounded(.down))
        let next = min(index + 1, points.count - 1)
        let share = place - Double(index)
        return NormalizedPoint(
            x: points[index].x + (points[next].x - points[index].x) * share,
            y: points[index].y + (points[next].y - points[index].y) * share)
    }

    /// The recorded picture's width in screen points at recording time `time`.
    public func pictureWidth(at time: Double) -> Double {
        pictureWidths[min(max(Int(((time - start) / Self.step).rounded()), 0), pictureWidths.count - 1)]
    }
}

/// The pointer as the output draws it: where it is at each moment and the presses it shows.
public struct CursorLayer: Sendable {
    /// Seconds a press is shown as a ring growing around the pointer.
    static let ringLength = 0.35

    public let path: SmoothCursor
    let presses: [(time: Double, point: NormalizedPoint)]

    init(path: SmoothCursor, presses: [(time: Double, point: NormalizedPoint)]) {
        self.path = path
        self.presses = presses
    }

    /// The press shown at recording time `time` and how far its ring has grown, from 0 to 1.
    func press(at time: Double) -> (point: NormalizedPoint, share: Double)? {
        guard let press = presses.last(where: { $0.time <= time && time < $0.time + Self.ringLength }) else {
            return nil
        }
        return (press.point, (time - press.time) / Self.ringLength)
    }
}

/// Every path a recording's pointer track gives, worked out once: they depend only on the track and the recording's
/// length, so an edit picks among them without reading the track again.
public struct CursorPaths: Sendable {
    /// The slowly smoothed path a zoom follows.
    let follow: SmoothCursor?
    /// The pointer drawn smoothed, and as it was.
    let smoothed: SmoothCursor?
    let raw: SmoothCursor?
    let presses: [(time: Double, point: NormalizedPoint)]

    public init(track: CursorTrack, duration: Double) {
        follow = SmoothCursor(track: track, duration: duration, width: SmoothCursor.camera)
        smoothed = SmoothCursor(track: track, duration: duration, width: SmoothCursor.drawn)
        raw = SmoothCursor(track: track, duration: duration, width: 0)
        presses = track.presses.compactMap { press in
            track.picturePoint(x: press.x, y: press.y, at: press.t).map { (press.t, $0) }
        }
    }

    /// The pointer drawn as `style` says; nil when it is hidden or never over the picture.
    func layer(_ style: CursorStyle) -> CursorLayer? {
        guard style.shown, let path = style.smoothed ? smoothed : raw else { return nil }
        return CursorLayer(path: path, presses: presses)
    }
}
