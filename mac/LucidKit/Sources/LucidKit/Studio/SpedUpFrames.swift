import Foundation

/// Which frames of an edit's sped-up sections the export writes. A section played `rate` times faster brings
/// `rate` times as many frames per second of output, more than the output's frame rate can show, so the export
/// keeps one frame per slot of the output's frame grid there and leaves out the rest.
///
/// The last frame before and the first frame at or after each moment a mark starts or ends are always kept, so
/// each mark starts and ends on the same pictures as it would with every frame, and a picture from while a mask
/// covered it shows unmasked no longer than the recording held it. Frames at normal speed are all kept.
struct SpedUpFrames: Sendable {
    /// What to do with the frame just read.
    enum Choice: Equatable {
        case drop
        case keep
        /// Keep it, and before it the frame read just before, which was left out.
        case keepAfterPrevious
    }

    /// Frames per second of the output; each slot of its grid is `1 / frameRate` seconds long.
    let frameRate: Double
    /// Output spans played faster than recorded, in order.
    let fast: [TimeSpan]
    /// Output times at which a mark starts or ends.
    let markTimes: [Double]
    /// The time of the frame read last, and whether it was kept.
    private var previous: (time: Double, kept: Bool)?
    /// The time of the frame kept last.
    private var kept: Double?

    /// Share of a slot a frame's time may fall short of the slot's start by, so a frame meant to start a slot
    /// and rounded onto the output clock still does.
    static let slack = 0.001
    /// Seconds within which a frame next to a section's edge counts as played at normal speed, since the
    /// composition rounds both the section's place and the frame's time to its clock.
    static let edge = 2 / Double(StudioComposition.timescale)

    init(frameRate: Double, fast: [TimeSpan], markTimes: [Double]) {
        self.frameRate = frameRate
        self.fast = fast
        self.markTimes = markTimes
    }

    /// The frames to keep for `map`'s output at `frameRate`, with `marks` already on the output's clock; nil when
    /// nothing is sped up.
    init?(map: StudioTimeMap, frameRate: Double, marks: RecordingAnnotations?) {
        // Sections at different speeds that meet are one span, so no frame where they meet counts as normal speed.
        var fast: [TimeSpan] = []
        for segment in map.segments where segment.rate > 1 {
            if let last = fast.last, abs(last.end - segment.outputStart) < Self.edge {
                fast[fast.count - 1].end = segment.outputEnd
            } else {
                fast.append(TimeSpan(start: segment.outputStart, end: segment.outputEnd))
            }
        }
        guard !fast.isEmpty, frameRate > 0 else { return nil }
        let times = (marks?.marks ?? []).flatMap { [$0.start] + ($0.end.map { [$0] } ?? []) }
        self.init(frameRate: frameRate, fast: fast, markTimes: times)
    }

    /// What to do with the frame at output time `time`, the next one read in order.
    mutating func choose(_ time: Double) -> Choice {
        let choice: Choice
        if let previous, let kept {
            if markTimes.contains(where: { previous.time < $0 && $0 <= time }) {
                choice = previous.kept ? .keep : .keepAfterPrevious
            } else if fast.contains(where: { $0.start + Self.edge <= time && time < $0.end - Self.edge }),
                slot(time) <= slot(kept)
            {
                choice = .drop
            } else {
                choice = .keep
            }
        } else {
            choice = .keep
        }
        if choice != .drop { kept = time }
        previous = (time, choice != .drop)
        return choice
    }

    /// Whether the frame read last, which was left out, is written after all when the output ends at `end` with no
    /// frame after it, because a mark starts or ends between the two.
    func keepsLast(until end: Double) -> Bool {
        guard let previous, !previous.kept else { return false }
        return markTimes.contains { previous.time < $0 && $0 < end }
    }

    /// The slot of the output's frame grid that output time `time` falls in.
    func slot(_ time: Double) -> Double { (time * frameRate + Self.slack).rounded(.down) }
}
