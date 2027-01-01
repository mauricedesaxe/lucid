import CoreMedia

/// One capture that writes a file of the recording: the screen with its sound, or the camera.
protocol RecordingTrack: AnyObject {
    func begin(at host: CMTime) throws
    func pause(at host: CMTime)
    func resume(at host: CMTime)
}

extension RecordingWriter: RecordingTrack {}

/// One recording's clock. Every track starts, pauses and resumes at the same host times, so a
/// moment captured on any track lands at the same recording time in every file.
final class RecordingClock {
    let tracks: [any RecordingTrack]
    /// The timeline every track follows; the controls and the pointer track read it.
    private(set) var timeline: RecordingTimeline?

    init(tracks: [any RecordingTrack]) {
        self.tracks = tracks
    }

    func begin(at host: CMTime) throws {
        timeline = RecordingTimeline(start: host)
        for track in tracks { try track.begin(at: host) }
    }

    func pause(at host: CMTime) {
        timeline?.pause(at: host)
        for track in tracks { track.pause(at: host) }
    }

    func resume(at host: CMTime) {
        timeline?.resume(at: host)
        for track in tracks { track.resume(at: host) }
    }
}
