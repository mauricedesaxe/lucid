import CoreGraphics
import CoreMedia
import Foundation
import Testing

@testable import LucidKit

/// Bounded checks of the recording rules, run on every case up to the bound named in each.
@Suite struct RecordingRuleTests {
    enum Action: Equatable { case pause(Int64), resume(Int64) }

    /// Every sequence of pause and resume requests, each no earlier than the one before.
    static func actionSequences(maxLength: Int, maxTime: Int64) -> [[Action]] {
        var result: [[Action]] = [[]]
        var frontier: [[Action]] = [[]]
        for _ in 0..<maxLength {
            var next: [[Action]] = []
            for sequence in frontier {
                let earliest: Int64 =
                    switch sequence.last {
                    case .pause(let t), .resume(let t): t
                    case nil: 0
                    }
                for time in earliest...maxTime {
                    next.append(sequence + [.pause(time)])
                    next.append(sequence + [.resume(time)])
                }
            }
            result += next
            frontier = next
        }
        return result
    }

    /// The obvious answer: recording time is the count of whole seconds since the start that were
    /// not paused; a sample inside a pause is not kept.
    static func expectedTime(of sample: Int64, after actions: [Action]) -> Int64? {
        var paused: [(Int64, Int64)] = []
        var openPause: Int64?
        for action in actions {
            switch action {
            case .pause(let t) where openPause == nil: openPause = t
            case .resume(let t): if let start = openPause { paused.append((start, t)); openPause = nil }
            default: break
            }
        }
        func isPaused(_ second: Int64) -> Bool {
            paused.contains { $0.0 <= second && second < $0.1 } || (openPause.map { second >= $0 } ?? false)
        }
        if isPaused(sample) { return nil }
        return (0..<sample).filter { !isPaused($0) }.count.int64
    }

    /// Pausing removes the same span from every track: any sample, from any track, captured at a
    /// moment gets the recording time of that moment; samples captured while paused are dropped;
    /// recording time never goes back. Bound: up to 5 requests at whole seconds 0 to 5, samples at
    /// every second 0 to 7.
    @Test func everyTrackMapsTheSameMomentToTheSameRecordingTime() {
        let sequences = Self.actionSequences(maxLength: 5, maxTime: 5)
        var checked = 0
        for actions in sequences {
            var timeline = RecordingTimeline(start: CMTime(value: 0, timescale: 1))
            for action in actions {
                switch action {
                case .pause(let t): timeline.pause(at: CMTime(value: t, timescale: 1))
                case .resume(let t): timeline.resume(at: CMTime(value: t, timescale: 1))
                }
            }
            // Screen frames, audio and pointer all ask the same timeline, in these units.
            let tracks = [CMTimeScale(1), 48_000, 1_000_000_000]
            var previous: CMTime?
            for sample in Int64(0)...7 {
                let expected = Self.expectedTime(of: sample, after: actions)
                for scale in tracks {
                    let host = CMTime(value: sample * Int64(scale), timescale: scale)
                    let got = timeline.recordingTime(at: host)
                    #expect(got.map { CMTimeGetSeconds($0) } == expected.map(Double.init), "\(actions) at \(sample)")
                }
                if let got = timeline.recordingTime(at: CMTime(value: sample, timescale: 1)) {
                    if let previous { #expect(got > previous, "\(actions) at \(sample)") }
                    previous = got
                }
                checked += 1
            }
        }
        #expect(checked == sequences.count * 8)
    }

    /// A track that keeps the timeline its calls build, as a RecordingWriter does.
    final class TimelineTrack: RecordingTrack {
        private(set) var timeline: RecordingTimeline?
        func begin(at host: CMTime) { timeline = RecordingTimeline(start: host) }
        func pause(at host: CMTime) { timeline?.pause(at: host) }
        func resume(at host: CMTime) { timeline?.resume(at: host) }
    }

    /// Every track of one recording, the screen with its sound and the camera, gives a moment
    /// the same recording time in its own file, whatever pauses and resumes came first. Bound:
    /// up to 4 pause or resume requests at whole seconds 0 to 5, samples at every second 0 to 7,
    /// run through RecordingClock on a screen track and a camera track.
    @Test func theScreenAndTheCameraShareOneRecordingTime() throws {
        let sequences = Self.actionSequences(maxLength: 4, maxTime: 5)
        var checked = 0
        for actions in sequences {
            let tracks = [TimelineTrack(), TimelineTrack()]
            let clock = RecordingClock(tracks: tracks)
            try clock.begin(at: CMTime(value: 0, timescale: 1))
            for action in actions {
                switch action {
                case .pause(let t): clock.pause(at: CMTime(value: t, timescale: 1))
                case .resume(let t): clock.resume(at: CMTime(value: t, timescale: 1))
                }
            }
            for sample in Int64(0)...7 {
                let expected = Self.expectedTime(of: sample, after: actions).map(Double.init)
                let host = CMTime(value: sample * 1_000_000_000, timescale: 1_000_000_000)
                #expect(
                    clock.timeline?.recordingTime(at: host).map(CMTimeGetSeconds) == expected, "\(actions) at \(sample)"
                )
                for track in tracks {
                    #expect(
                        track.timeline?.recordingTime(at: host).map(CMTimeGetSeconds) == expected,
                        "\(actions) at \(sample)")
                }
                checked += 1
            }
        }
        #expect(checked == sequences.count * 8)
    }

    /// Every key press falls in exactly one typing burst, and presses under a second apart share
    /// one. Bound: every sequence of up to 5 presses, in any order, at half seconds 0 to 3.
    @Test func typingBurstsCoverEveryPressOnce() {
        let times = stride(from: 0.0, through: 3.0, by: 0.5).map { $0 }
        var sequences: [[Double]] = [[]]
        var frontier: [[Double]] = [[]]
        for _ in 0..<5 {
            frontier = frontier.flatMap { sequence in times.map { sequence + [$0] } }
            sequences += frontier
        }
        for presses in sequences {
            var bursts = TypingBursts()
            for press in presses { bursts.add(pressAt: press) }
            // The obvious answer: sort, and start a new burst wherever two presses are over a
            // second apart.
            var expected: [TypingBurst] = []
            for press in presses.sorted() {
                if let last = expected.last, press - last.end <= TypingBursts.gap {
                    expected[expected.count - 1].end = press
                } else {
                    expected.append(TypingBurst(start: press, end: press))
                }
            }
            #expect(bursts.bursts == expected, "\(presses)")
            for press in presses {
                #expect(bursts.bursts.filter { $0.start <= press && press <= $0.end }.count == 1, "\(presses)")
            }
        }
    }

    /// The cursor track never records which key was typed: pressing any key, with any modifier,
    /// saves the same track. Bound: every virtual key code 0 to 127, with no modifier, Shift,
    /// Command and Option, pressed and released, through the event tap's own callback.
    @Test func theCursorTrackIsTheSameWhicheverKeyIsPressed() throws {
        let timeline = RecordingTimeline(start: .zero)
        let pressedAt = CMTime(value: 2, timescale: 1)
        let modifiers: [CGEventFlags] = [[], .maskShift, .maskCommand, .maskAlternate]
        var tracks: Set<Data> = []
        var cases = 0
        for code in CGKeyCode(0)...127 {
            for flags in modifiers {
                for down in [true, false] {
                    let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down))
                    event.flags = flags
                    let log = KeyPressLog(clock: { pressedAt })
                    let proxy = try #require(OpaquePointer(bitPattern: 1))
                    _ = typingTapCallback(
                        proxy, down ? .keyDown : .keyUp, event, Unmanaged.passUnretained(log).toOpaque())
                    var events = CursorEvents()
                    for press in log.all { events.key(.keyDown, at: press) }
                    let track = events.track(timeline: timeline, sources: [], typingAvailable: true)
                    #expect(track.typing == (down ? [TypingBurst(start: 2, end: 2)] : []))
                    if down { tracks.insert(try RecordingManifest.encoder().encode(track)) }
                    cases += 1
                }
            }
        }
        #expect(cases == 128 * 4 * 2)
        #expect(tracks.count == 1)
    }
}

extension Int {
    fileprivate var int64: Int64 { Int64(self) }
}
