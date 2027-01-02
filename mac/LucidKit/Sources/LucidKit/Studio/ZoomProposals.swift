import Foundation

/// Zooms the studio proposes from a recording's pointer track: one over each group of presses close in time, zoomed
/// on where they were, and one over each typing burst, zoomed on the last press up to 15 s before it, where the text
/// most likely goes, or following the pointer when there is none. Proposals at most 1 s apart become one, following
/// the pointer when their points are far apart.
public enum ZoomProposals {
    /// Presses at most this many seconds apart share a zoom.
    static let pressGap = 3.0
    /// Seconds a zoom starts before the first press of its group, and lasts after its last.
    static let leadIn = 0.8
    static let holdAfterPress = 1.8
    /// Seconds a zoom starts before a typing burst, and lasts after it.
    static let leadInTyping = 0.6
    static let holdAfterTyping = 1.2
    /// Proposals at most this many seconds apart become one.
    static let joinGap = 1.0
    /// How long a press stays the likely place of typing after it.
    static let typingReach = 15.0

    /// The proposed zooms for `track` on a recording `duration` seconds long, in order and apart.
    public static func propose(from track: CursorTrack, duration: Double, level: Double = 2) -> [ZoomSegment] {
        var spans: [(span: TimeSpan, points: [NormalizedPoint])] = []
        let presses = track.presses.compactMap { press -> (Double, NormalizedPoint)? in
            guard let point = track.picturePoint(x: press.x, y: press.y, at: press.t),
                (0...1).contains(point.x), (0...1).contains(point.y), (0..<duration).contains(press.t)
            else { return nil }
            return (press.t, point)
        }
        var group: [(Double, NormalizedPoint)] = []
        func closeGroup() {
            guard let first = group.first, let last = group.last else { return }
            spans.append(
                (TimeSpan(start: first.0 - leadIn, end: last.0 + holdAfterPress), group.map(\.1)))
            group = []
        }
        for press in presses {
            if let last = group.last, press.0 - last.0 > pressGap { closeGroup() }
            group.append(press)
        }
        closeGroup()
        for burst in track.typing where burst.start < duration {
            let place = presses.last { $0.0 <= burst.start && burst.start - $0.0 <= typingReach }?.1
            spans.append(
                (
                    TimeSpan(start: burst.start - leadInTyping, end: burst.end + holdAfterTyping),
                    place.map { [$0] } ?? []
                ))
        }
        spans.sort { $0.span.start < $1.span.start }
        var joined: [(span: TimeSpan, points: [NormalizedPoint])] = []
        for proposal in spans {
            if let last = joined.last, proposal.span.start - last.span.end <= joinGap {
                joined[joined.count - 1].span.end = max(last.span.end, proposal.span.end)
                joined[joined.count - 1].points += proposal.points
            } else {
                joined.append(proposal)
            }
        }
        return joined.compactMap { proposal in
            let span = TimeSpan(start: max(0, proposal.span.start), end: min(duration, proposal.span.end))
            guard span.length >= ZoomSegment.shortest else { return nil }
            let points = proposal.points
            let focus =
                points.isEmpty
                ? NormalizedPoint(x: 0.5, y: 0.5)
                : NormalizedPoint(
                    x: points.map(\.x).reduce(0, +) / Double(points.count),
                    y: points.map(\.y).reduce(0, +) / Double(points.count))
            // Points further apart than a zoomed view shows are followed instead of all missed but one.
            let reach = 0.5 / level
            let spread = points.contains { abs($0.x - focus.x) > reach || abs($0.y - focus.y) > reach }
            return ZoomSegment(span: span, level: level, focus: focus, followsCursor: points.isEmpty || spread)
        }
    }
}
