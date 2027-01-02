import CoreMedia
import Testing

@testable import LucidKit

/// Every frame an export writes starts on its own tick of the export's video clock, later than the frame before it,
/// and a recorded frame is left out only when the next one starts within one tick of it. The writer times each frame
/// on that clock, and two frames on one tick can make it fail.
struct VideoClockTests {
    typealias Generator = ZoomAlignmentTests.Generator

    /// Frame times shaped like an edited recording's: a 600 clock, the composition's nanosecond and microsecond clocks,
    /// frames a nanosecond either side of a 1/30 s tick, a microsecond apart, and repeated.
    static func frames(_ random: inout Generator) -> [CMTime] {
        var times: [CMTime] = []
        var t = random.between(0, 2)
        for _ in 0..<Int(random.between(1, 60)) {
            switch random.next() % 6 {
            case 0: times.append(CMTime(value: CMTimeValue((t * 600).rounded()), timescale: 600))
            case 1: times.append(CMTime(value: CMTimeValue((t * 1e9).rounded()), timescale: 1_000_000_000))
            case 2:
                let tick = (t * 30).rounded(.up) / 30
                let ns = CMTimeValue((tick * 1e9).rounded()) + CMTimeValue(random.next() % 3) - 1
                times.append(CMTime(value: ns, timescale: 1_000_000_000))
            case 3: times.append(CMTime(value: CMTimeValue((t * 3e6).rounded()), timescale: 3_000_000))
            case 4: times.append(CMTime(value: CMTimeValue((t * 1e6).rounded()) + 1, timescale: 1_000_000))
            default: times.append(times.last ?? .zero)
            }
            t =
                max(t, (times.last ?? .zero).seconds)
                + [0, 0.000001, 0.0005, 1.0 / 120, 1.0 / 60, 0.1][Int(random.next() % 6)]
        }
        return times.sorted()
    }

    static func marks(_ random: inout Generator) -> RecordingAnnotations? {
        guard random.chance(0.7) else { return nil }
        let box = StillMark(
            shape: .box(NormalizedRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)), color: RGBA(hex: 0xFF3B30))
        let marks = (0..<Int(random.between(1, 5))).map { _ in
            let start = random.between(0, 4)
            return TimedMark(mark: box, start: start, end: random.chance(0.8) ? start + random.between(0, 1) : nil)
        }
        return RecordingAnnotations(
            video: AnnotatedVideo(name: RecordingPackager.videoFile, width: 320, height: 180), marks: marks)
    }

    /// The tick the writer puts `time` on.
    static func tick(_ time: CMTime) -> CMTimeValue {
        CMTimeConvertScale(time, timescale: RecordingExporter.videoClock, method: .roundHalfAwayFromZero).value
    }

    @Test func eachWrittenFrameHasItsOwnTick() throws {
        var random = Generator(state: 20_270_102)
        for _ in 0..<5_000 {
            let frames = Self.frames(&random)
            let annotations = Self.marks(&random)
            let motionRate: Int32? = random.chance(0.7) ? 30 : nil
            let end = try #require(frames.last).seconds + random.between(0, 0.05)
            var written: [CMTime] = []
            var leftOut: [Int] = []
            for (index, frame) in frames.enumerated() {
                let until = index + 1 < frames.count ? frames[index + 1].seconds : end
                var differ = random
                _ = random.next()
                let times = RecordingExporter.pieceTimes(
                    of: frame, until: until, annotations: annotations, motionRate: motionRate
                ) { _, _ in differ.chance(0.8) }
                if times.isEmpty && until - frame.seconds >= 1.0 / Double(RecordingExporter.videoClock) {
                    leftOut.append(index)
                }
                written += times
            }
            let ticks = written.map(Self.tick)
            let shared = zip(ticks, ticks.dropFirst()).filter { $0.0 >= $0.1 }
            #expect(
                shared.isEmpty && leftOut.isEmpty,
                "ticks out of order \(shared), frames left out \(leftOut) of \(frames)")
            if !shared.isEmpty || !leftOut.isEmpty { return }
        }
    }
}
