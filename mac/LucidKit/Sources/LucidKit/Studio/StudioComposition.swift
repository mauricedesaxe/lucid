import AVFoundation

/// The edited recording as AVFoundation plays and reads it: each segment of a time map inserted in order from the
/// untouched recording and stretched to its speed. Nothing is written; the recording's files stay as they are.
public enum StudioComposition {
    /// Fine enough that a segment's stretched length rounds by less than a microsecond.
    static let timescale: CMTimeScale = 1_000_000

    static func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: timescale) }

    /// A composition of `asset`'s video and sound tracks laid out as `map` says.
    public static func make(from asset: AVAsset, map: StudioTimeMap) async throws -> AVMutableComposition {
        let composition = AVMutableComposition()
        let videos = try await asset.loadTracks(withMediaType: .video)
        let sounds = try await asset.loadTracks(withMediaType: .audio)
        for source in videos + sounds {
            guard
                let track = composition.addMutableTrack(
                    withMediaType: source.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { continue }
            let (range, transform) = try await source.load(.timeRange, .preferredTransform)
            track.preferredTransform = transform
            for segment in map.segments {
                // A sound track may end a little before the picture; insert only what it has.
                let start = time(segment.source.start), end = min(time(segment.source.end), range.end)
                let at = time(segment.outputStart)
                guard end > start else { continue }
                try track.insertTimeRange(CMTimeRange(start: start, end: end), of: source, at: at)
                if segment.rate != 1 {
                    let inserted = CMTimeRange(start: at, duration: end - start)
                    track.scaleTimeRange(inserted, toDuration: time((end - start).seconds / segment.rate))
                }
            }
        }
        return composition
    }

    /// Adds `source`, a video track of another file on the same recording clock, to `composition` laid out as `map`
    /// says, and returns its track's id.
    static func add(_ source: AVAssetTrack, to composition: AVMutableComposition, map: StudioTimeMap) async throws
        -> CMPersistentTrackID?
    {
        guard
            let track = composition.addMutableTrack(
                withMediaType: source.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return nil }
        let range = try await source.load(.timeRange)
        for segment in map.segments {
            // The camera may start or end a little apart from the screen; insert only what it has.
            let start = max(time(segment.source.start), range.start), end = min(time(segment.source.end), range.end)
            guard end > start else { continue }
            let at = time(segment.outputStart + (start.seconds - segment.source.start) / segment.rate)
            try track.insertTimeRange(CMTimeRange(start: start, end: end), of: source, at: at)
            if segment.rate != 1 {
                track.scaleTimeRange(
                    CMTimeRange(start: at, duration: end - start),
                    toDuration: time((end - start).seconds / segment.rate))
            }
        }
        return track.trackID
    }
}
