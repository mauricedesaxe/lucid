import CoreGraphics
import CoreMedia
import Foundation

/// The pointer and typing track saved beside a recording as `cursor.json`.
///
/// Every time is in seconds of recording time, the clock `recording.mp4` and `audio.m4a` use.
/// Positions are global screen points with the origin at the top-left of the main display; each
/// entry of `sources` says where the recorded picture sat on screen from its time on. Typing is
/// kept only as bursts: no key, character or count is ever stored.
public struct CursorTrack: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var version = CursorTrack.currentVersion
    public var sources: [SourceFrame]
    public var moves: [PointerSample]
    public var clicks: [Click]
    public var typing: [TypingBurst]
    /// False when Input Monitoring was off, so typing could not be noticed at all.
    public var typingAvailable: Bool

    public struct SourceFrame: Codable, Sendable, Equatable {
        public var t: Double
        public var x: Double
        public var y: Double
        public var width: Double
        public var height: Double
    }

    public struct PointerSample: Codable, Sendable, Equatable {
        public var t: Double
        public var x: Double
        public var y: Double
    }

    public struct Click: Codable, Sendable, Equatable {
        public var t: Double
        public var x: Double
        public var y: Double
        public var button: MouseButton
        public var phase: Phase

        public enum Phase: String, Codable, Sendable { case down, up }
    }

    public enum MouseButton: String, Codable, Sendable { case left, right, other }
}

public struct TypingBurst: Codable, Sendable, Equatable {
    public var start: Double
    public var end: Double
}

/// Groups key presses into bursts: presses closer than `gap` seconds share one burst.
public struct TypingBursts: Sendable, Equatable {
    public static let gap = 1.0

    public private(set) var bursts: [TypingBurst] = []

    public init() {}

    public mutating func add(pressAt time: Double) {
        if let last = bursts.last, time >= last.start {
            if time - last.end <= Self.gap {
                bursts[bursts.count - 1].end = max(last.end, time)
            } else {
                bursts.append(TypingBurst(start: time, end: time))
            }
            return
        }
        // A press older than the last burst's start: merge it in order.
        var sorted = bursts + [TypingBurst(start: time, end: time)]
        sorted.sort { $0.start < $1.start }
        bursts = sorted.reduce(into: []) { merged, burst in
            if let last = merged.last, burst.start - last.end <= Self.gap {
                merged[merged.count - 1].end = max(last.end, burst.end)
            } else {
                merged.append(burst)
            }
        }
    }
}

/// Raw pointer and typing events on the host clock, gathered while recording.
///
/// They are mapped to recording time only at the end, through the same timeline the writer
/// used, so pauses cut the pointer exactly where they cut the picture and sound.
public struct CursorEvents: Sendable {
    struct Move: Sendable { var host: CMTime; var point: CGPoint }
    struct ClickEvent: Sendable {
        var host: CMTime
        var point: CGPoint
        var button: CursorTrack.MouseButton
        var phase: CursorTrack.Click.Phase
    }

    private(set) var moves: [Move] = []
    private(set) var clicks: [ClickEvent] = []
    private(set) var keyPresses: [CMTime] = []

    public init() {}

    public mutating func move(to point: CGPoint, at host: CMTime) {
        moves.append(Move(host: host, point: point))
    }

    public mutating func click(
        _ button: CursorTrack.MouseButton, _ phase: CursorTrack.Click.Phase, at point: CGPoint, host: CMTime
    ) {
        clicks.append(ClickEvent(host: host, point: point, button: button, phase: phase))
    }

    /// Notes that a key went down. It takes only the event's type, so which key, its character
    /// and its modifiers never reach the track.
    public mutating func key(_ type: CGEventType, at host: CMTime) {
        guard type == .keyDown else { return }
        keyPresses.append(host)
    }

    /// The saved track: every event mapped through the recording's timeline, events captured
    /// before the start or during a pause left out.
    public func track(
        timeline: RecordingTimeline, sources: [(host: CMTime, rect: CGRect)], typingAvailable: Bool
    ) -> CursorTrack {
        func time(_ host: CMTime) -> Double? { timeline.recordingTime(at: host)?.seconds }

        var bursts = TypingBursts()
        for press in keyPresses { if let t = time(press) { bursts.add(pressAt: t) } }
        return CursorTrack(
            sources: sources.map { source in
                CursorTrack.SourceFrame(
                    t: time(source.host) ?? timeline.elapsed(at: source.host).seconds,
                    x: source.rect.minX, y: source.rect.minY,
                    width: source.rect.width, height: source.rect.height)
            },
            moves: moves.compactMap { move in
                time(move.host).map { CursorTrack.PointerSample(t: $0, x: move.point.x, y: move.point.y) }
            },
            clicks: clicks.compactMap { click in
                time(click.host).map {
                    CursorTrack.Click(
                        t: $0, x: click.point.x, y: click.point.y, button: click.button, phase: click.phase)
                }
            },
            typing: bursts.bursts,
            typingAvailable: typingAvailable)
    }
}
