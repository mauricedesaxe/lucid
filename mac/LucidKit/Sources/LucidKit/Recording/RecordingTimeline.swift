import CoreMedia

/// Maps host-clock times to recording time.
///
/// Screen frames, both audio tracks and the pointer all go through one timeline, so a pause
/// removes the same span from every track. A sample is judged by the moment it was captured,
/// not the moment it arrives, so a late buffer never lands on the wrong side of a pause.
public struct RecordingTimeline: Sendable, Equatable {
    struct Pause: Sendable, Equatable {
        var start: CMTime
        var end: CMTime
    }

    /// Host time at which recording time is zero.
    public let start: CMTime
    private(set) var pauses: [Pause] = []
    private var openPause: CMTime?

    public init(start: CMTime) {
        self.start = start
    }

    public var isPaused: Bool { openPause != nil }

    /// Starts a pause at a host time; one asked for before the start, or before the last pause
    /// ended, begins there instead. A pause while already paused is ignored.
    public mutating func pause(at time: CMTime) {
        guard openPause == nil else { return }
        openPause = max(time, pauses.last?.end ?? start)
    }

    /// Ends the open pause at a host time; a time before the pause began ends it where it began.
    public mutating func resume(at time: CMTime) {
        guard let pauseStart = openPause else { return }
        pauses.append(Pause(start: pauseStart, end: max(time, pauseStart)))
        openPause = nil
    }

    /// Recording time of a sample captured at a host time, or nil when it was captured before the
    /// start or during a pause.
    public func recordingTime(at time: CMTime) -> CMTime? {
        guard time >= start else { return nil }
        if let openPause, time >= openPause { return nil }
        var paused = CMTime.zero
        for pause in pauses {
            if time < pause.start { break }
            if time < pause.end { return nil }
            paused = paused + (pause.end - pause.start)
        }
        return time - start - paused
    }

    /// How much has been recorded by a host time: it stops growing while paused.
    public func elapsed(at time: CMTime) -> CMTime {
        let end = min(time, openPause ?? time)
        guard end > start else { return .zero }
        let paused = pauses.filter { $0.end <= end }.reduce(CMTime.zero) { $0 + ($1.end - $1.start) }
        return end - start - paused
    }
}

extension CMTime {
    /// A host-clock time from seconds since the Mac started, as `NSEvent.timestamp` gives it.
    public init(hostSeconds seconds: TimeInterval) {
        self = CMTime(seconds: seconds, preferredTimescale: 1_000_000_000)
    }

    /// Now, on the host clock that ScreenCaptureKit stamps its buffers with.
    public static var hostNow: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }
}
