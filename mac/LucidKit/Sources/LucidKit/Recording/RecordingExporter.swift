import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation

/// Writes `export.mp4`, the recording meant for sharing: every frame of recording.mp4 with the masks shown at its
/// time burned in first and the other marks drawn over them, and the sound copied as it is. When the recording has
/// a studio edit (project.json), the export plays that edit: trimmed and cut parts left out, sped-up sections
/// faster with one frame kept per frame of the recording's frame rate, the picture cropped and zoomed as the edit
/// says with every mark moved and scaled with it, the pointer drawn from cursor.json, and each mark shown wherever
/// the output plays a moment it shows at. recording.mp4 stays the untouched original on this Mac.
public enum RecordingExporter {
    public static let exportFile = "export.mp4"
    /// Where the export is written until it is complete, so a failed or stopped export leaves no export.mp4.
    static let partialFile = "export.partial.mp4"
    /// How long an export may write nothing before it counts as stalled: AVFoundation's sped-up sound reader
    /// sometimes never returns a sample, mostly under heavy load.
    static let stallLimit: Duration = .seconds(30)
    /// Reads a sound track's next sample; nil once it has no more.
    typealias SoundRead = @Sendable (AVAssetReaderTrackOutput) -> CMSampleBuffer?
    /// Ticks a second of the clock the export's picture is timed on. The writer times each frame on it, and two
    /// frames on one tick make it fail now and then with -16364.
    static let videoClock: CMTimeScale = 600

    public enum Failure: Error, Equatable, LocalizedError {
        case marksUnreadable(String)
        case projectUnreadable(String)
        case noVideo
        case cannotDraw
        case reader(String)
        case writer(String)
        case stalled

        public var errorDescription: String? {
            switch self {
            case .marksUnreadable(let reason):
                "Lucid cannot read this recording's marks, so it will not export it: \(reason)"
            case .projectUnreadable(let reason):
                "Lucid cannot read this recording's edits, so it will not export it: \(reason)"
            case .noVideo: "The recording has no video to export."
            case .cannotDraw: "Lucid could not draw the marks on a frame, so it stopped the export."
            case .reader(let reason): "Lucid could not read the recording: \(reason)"
            case .writer(let reason): "Lucid could not write export.mp4: \(reason)"
            case .stalled:
                "The export stalled twice, so Lucid stopped it. Export again, ideally while this Mac is less busy."
            }
        }
    }

    /// The marks saved in `folder`, or nil when it has no annotations.json; throws when the file cannot be read.
    static func marks(in folder: URL) throws -> RecordingAnnotations? {
        do {
            return try RecordingAnnotations.read(in: folder)
        } catch {
            throw Failure.marksUnreadable(error.localizedDescription)
        }
    }

    /// The studio edit saved in `folder` for a recording `duration` seconds long, or nil when it has no
    /// project.json; throws when the file cannot be read or leaves almost nothing of the recording.
    static func edit(in folder: URL, duration: Double) throws -> StudioEdit? {
        do {
            let project = try StudioProject.read(in: folder)
            try project?.checkLengths(duration: duration)
            return project?.edit
        } catch {
            throw Failure.projectUnreadable(error.localizedDescription)
        }
    }

    /// Exports the recording in `folder` to `export.mp4` beside it and returns its URL. `progress` hears the share
    /// of the recording written so far, from 0 to 1, from a background queue.
    @discardableResult
    public static func export(folder: URL, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws
        -> URL
    {
        try await export(folder: folder, progress: progress, stallLimit: stallLimit) { $0.copyNextSampleBuffer() }
    }

    /// Exports as above, trying once more when the first try stalls, writing nothing for `stallLimit`; each sound
    /// sample is read with `readSound`.
    static func export(
        folder: URL, progress: @escaping @Sendable (Double) -> Void, stallLimit: Duration,
        readSound: @escaping SoundRead
    ) async throws -> URL {
        let annotations = try marks(in: folder)
        let source = AVURLAsset(url: folder.appending(path: RecordingPackager.videoFile))
        let duration = try await length(of: source)
        let edit = try edit(in: folder, duration: duration) ?? .none
        let frames = StudioFrames(edit: edit, track: CursorTrack.read(in: folder), duration: duration)
        let partial = folder.appending(path: partialFile)
        let output = folder.appending(path: exportFile)
        do {
            let map = StudioTimeMap(edit: edit, duration: duration)
            let job: ExportJob
            if !edit.changesTime {
                job = ExportJob(
                    asset: source, destination: partial, annotations: annotations, decodesSound: false,
                    spedUp: nil, frames: frames.isPlain ? nil : frames, map: map, stallLimit: stallLimit,
                    readSound: readSound, progress: progress)
            } else {
                let marks = annotations.map(map.mapped)
                job = ExportJob(
                    asset: try await StudioComposition.make(from: source, map: map), destination: partial,
                    annotations: marks, decodesSound: true,
                    spedUp: frameRate(in: folder).flatMap { SpedUpFrames(map: map, frameRate: $0, marks: marks) },
                    frames: frames.isPlain ? nil : frames, map: map, stallLimit: stallLimit,
                    readSound: readSound, progress: progress)
            }
            do {
                try? FileManager.default.removeItem(at: partial)
                try await job.run()
            } catch Failure.stalled {
                try? FileManager.default.removeItem(at: partial)
                try await job.run()
            }
            try? FileManager.default.removeItem(at: output)
            try FileManager.default.moveItem(at: partial, to: output)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
        return output
    }

    /// The frame rate the recording in `folder` was captured at, as recording.json gives it; nil without one, and
    /// the export then keeps every frame of a sped-up section.
    static func frameRate(in folder: URL) -> Double? {
        guard let data = try? Data(contentsOf: folder.appending(path: RecordingManifest.fileName)),
            let manifest = try? RecordingManifest.decoder().decode(RecordingManifest.self, from: data),
            manifest.video.frameRate > 0
        else { return nil }
        return Double(manifest.video.frameRate)
    }

    /// Seconds from the start of `asset` to the end of its picture or sound, whichever is later.
    static func length(of asset: AVAsset) async throws -> Double {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.noVideo }
        let range = try await track.load(.timeRange)
        return max(range.end, try await asset.load(.duration)).seconds
    }

    /// Removes an export made before the marks changed, so no file meant for sharing misses a newer mask.
    public static func removeExport(in folder: URL) {
        try? FileManager.default.removeItem(at: folder.appending(path: exportFile))
    }

    /// When each exported copy of a source frame starts, on ticks of `videoClock`: the frame's own time, then every
    /// mark start or end that falls while it is on screen, so a mark shows only from its start to its end even on a
    /// frame held for seconds. Each copy takes the marks of its rounded times, so a start is rounded down and an end
    /// up: a mark whose end falls between two ticks would otherwise stay on the copy cut at its end, held for seconds.
    /// When the output moves between frames, as a zoom or the pointer does, a copy also starts every
    /// `1 / motionRate` seconds, so the move plays smoothly over a frame held still.
    /// `differ(a, b)` says whether the output looks different at output time `b` than at `a`; a motion copy starts
    /// only where it does, so a still stretch stays one frame.
    /// Each copy starts on a later tick than the one before and before the tick of `until`, where the next frame
    /// starts, so no two written frames share a tick; a frame that starts on the same tick as the next one has no
    /// copy at all.
    static func pieceTimes(
        of start: CMTime, until: Double, annotations: RecordingAnnotations?, motionRate: Int32? = nil,
        differ: (Double, Double) -> Bool = { _, _ in true }
    ) -> [CMTime] {
        let first = onClock(start.seconds), last = onClock(until)
        guard first < last else { return [] }
        var cuts: [CMTimeValue] = []
        if let annotations {
            cuts += annotations.marks.map { tick($0.start, up: false) }
            cuts += annotations.marks.compactMap { $0.end.map { tick($0, up: true) } }
        }
        if let motionRate, motionRate > 0 {
            var index = CMTimeValue((start.seconds * Double(motionRate)).rounded(.down)) + 1
            var shown = start.seconds
            while Double(index) / Double(motionRate) < until {
                let time = Double(index) / Double(motionRate)
                if differ(shown, time) {
                    cuts.append(onClock(time))
                    shown = time
                }
                index += 1
            }
        }
        let ticks = [first] + Set(cuts).sorted().filter { first < $0 && $0 < last }
        return ticks.map { CMTime(value: $0, timescale: videoClock) }
    }

    /// The tick of `videoClock` nearest `seconds`.
    static func onClock(_ seconds: Double) -> CMTimeValue {
        CMTimeValue((seconds * Double(videoClock)).rounded())
    }

    /// `seconds` on `videoClock`, rounded down or up as the time comparisons of the marks see it.
    private static func tick(_ seconds: Double, up: Bool) -> CMTimeValue {
        var value = onClock(seconds)
        while up ? Double(value) / Double(videoClock) < seconds : Double(value) / Double(videoClock) > seconds {
            value += up ? 1 : -1
        }
        return value
    }

    /// One video frame with the marks shown during `[from, to)` burned in, framed and with the pointer drawn as
    /// `frames` says for the recording moment `map` plays at `from`; the frame as it is when nothing is drawn.
    static func render(
        _ frame: CVPixelBuffer, annotations: RecordingAnnotations?, from: Double, to: Double, pool: CVPixelBufferPool?,
        frames: StudioFrames? = nil, map: StudioTimeMap? = nil
    ) throws
        -> CVPixelBuffer
    {
        let marks = annotations?.marks(from: from, to: to) ?? []
        guard !marks.isEmpty || frames != nil else { return frame }
        guard let image = cgImage(frame) else { throw Failure.cannotDraw }
        let redacted =
            if let frames {
                StudioFrameRenderer.render(
                    image, at: map?.source(at: from) ?? from, marks: marks, frames: frames,
                    size: PixelSize(width: image.width, height: image.height))
            } else {
                StillMarkRenderer.burn(marks, into: image)
            }
        guard let redacted, let pool, let out = draw(redacted.image, pool: pool) else { throw Failure.cannotDraw }
        return out
    }

    /// `frame` as the writer can encode it. The writer converts only frames backed by an IOSurface, and the reader
    /// hands out one without where a sped-up section ends on a recorded frame, a microsecond before the next frame.
    /// `pieceTimes` leaves that frame out when both fall on one tick of `videoClock`; when a tick starts between
    /// them it is written, so it is copied into a frame from `pool`, with its colour tags.
    static func encodable(_ frame: CVPixelBuffer, pool: CVPixelBufferPool?) throws -> CVPixelBuffer {
        guard CVPixelBufferGetIOSurface(frame) == nil else { return frame }
        guard let image = cgImage(frame), let pool, let copy = draw(image, pool: pool) else {
            throw Failure.writer("a frame could not be copied")
        }
        CVBufferPropagateAttachments(frame, copy)
        return copy
    }

    /// Copies a 32BGRA frame's pixels into an sRGB image.
    static func cgImage(_ frame: CVPixelBuffer) -> CGImage? {
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_32BGRA,
            let context = CGContext(
                data: CVPixelBufferGetBaseAddress(frame), width: CVPixelBufferGetWidth(frame),
                height: CVPixelBufferGetHeight(frame),
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(frame), space: StillRenderer.colorSpace,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { return nil }
        return context.makeImage()
    }

    /// A new 32BGRA frame from `pool` holding `image`.
    static func draw(_ image: CGImage, pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard
            let context = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer), width: CVPixelBufferGetWidth(buffer),
                height: CVPixelBufferGetHeight(buffer),
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: StillRenderer.colorSpace,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { return nil }
        context.draw(
            image, in: CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)))
        return buffer
    }
}

/// One export: reads the recording, renders each frame once the next frame's time says how long it shows, and
/// writes the frames and the sound to a fast-start MP4. The sound is copied as it is, or decoded and encoded again
/// when `decodesSound` is set, as an edit's sped-up sections and joins need. `spedUp` leaves out the frames of
/// sped-up sections the output's frame rate cannot show.
private final class ExportJob: @unchecked Sendable {
    let asset: AVAsset
    let destination: URL
    let annotations: RecordingAnnotations?
    let decodesSound: Bool
    let spedUp: SpedUpFrames?
    let frames: StudioFrames?
    let map: StudioTimeMap
    let progress: @Sendable (Double) -> Void
    let stallLimit: Duration
    let readSound: RecordingExporter.SoundRead

    /// Frames a second drawn over a held frame while the output moves.
    static let motionRate: Int32 = 30

    init(
        asset: AVAsset, destination: URL, annotations: RecordingAnnotations?, decodesSound: Bool,
        spedUp: SpedUpFrames?, frames: StudioFrames?, map: StudioTimeMap, stallLimit: Duration,
        readSound: @escaping RecordingExporter.SoundRead, progress: @escaping @Sendable (Double) -> Void
    ) {
        self.asset = asset
        self.destination = destination
        self.annotations = annotations
        self.decodesSound = decodesSound
        self.spedUp = spedUp
        self.frames = frames
        self.map = map
        self.stallLimit = stallLimit
        self.readSound = readSound
        self.progress = progress
    }

    /// An H.264 input of this size and frame rate, tagged as Rec. 709.
    private static func videoInput(width: Int, height: Int, fps: Int) -> AVAssetWriterInput {
        AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoColorPropertiesKey: [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
                ],
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: Int(Double(width * height) * Double(fps) * 0.08),
                    AVVideoExpectedSourceFrameRateKey: fps,
                    AVVideoMaxKeyFrameIntervalKey: fps * 2,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                ],
            ])
    }

    /// A reader output and writer input for each sound track: passed through as they are, or decoded and encoded
    /// again when the composition changes the sound's timing.
    private func audioLanes(_ tracks: [AVAssetTrack], reader: AVAssetReader, writer: AVAssetWriter) async throws
        -> [(AVAssetReaderTrackOutput, AVAssetWriterInput)]
    {
        var audio: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        for audioTrack in tracks {
            let hint = try await audioTrack.load(.formatDescriptions).first
            let out: AVAssetReaderTrackOutput
            let input: AVAssetWriterInput
            if decodesSound {
                let format = hint.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
                let rate = format.map { $0.mSampleRate } ?? 48_000
                let channels = min(2, max(1, Int(format?.mChannelsPerFrame ?? 2)))
                out = AVAssetReaderTrackOutput(
                    track: audioTrack,
                    outputSettings: [
                        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
                    ])
                // Sped-up speech keeps its pitch.
                out.audioTimePitchAlgorithm = .spectral
                input = AVAssetWriterInput(
                    mediaType: .audio,
                    outputSettings: [
                        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
                    ])
            } else {
                out = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
                input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
            }
            reader.add(out)
            writer.add(input)
            audio.append((out, input))
        }
        return audio
    }

    func run() async throws {
        typealias Failure = RecordingExporter.Failure
        let asset = asset
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.noVideo }
        let (size, frameRate, range) = try await track.load(.naturalSize, .nominalFrameRate, .timeRange)
        let duration = try await asset.load(.duration)
        let end = max(range.end, duration).seconds
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw Failure.reader(error.localizedDescription) }
        let videoOut = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
        videoOut.alwaysCopiesSampleData = false
        reader.add(videoOut)

        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: destination, fileType: .mp4) } catch {
            throw Failure.writer(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = true
        let width = Int(size.width), height = Int(size.height)
        let moves = frames?.moves == true
        let fps = max(moves ? Int(Self.motionRate) : 1, Int(frameRate.rounded()))
        let videoIn = Self.videoInput(width: width, height: height, fps: fps)
        videoIn.mediaTimeScale = RecordingExporter.videoClock
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoIn,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])
        writer.add(videoIn)

        let audio = try await audioLanes(audioTracks, reader: reader, writer: writer)

        guard reader.startReading() else { throw Failure.reader(reader.error?.localizedDescription ?? "cannot start") }
        guard writer.startWriting() else { throw Failure.writer(writer.error?.localizedDescription ?? "cannot start") }
        writer.startSession(atSourceTime: .zero)

        let watch = ExportWatch()
        let video = VideoLane(
            output: videoOut, input: videoIn, adaptor: adaptor, annotations: annotations, spedUp: spedUp, end: end,
            watch: watch, progress: progress)
        video.frames = frames
        video.map = map
        video.motionRate = moves ? Self.motionRate : nil
        let sounds = audio.enumerated().map { index, lane in
            AudioLane(output: lane.0, input: lane.1, label: "audio\(index)", watch: watch, read: readSound)
        }
        let lanes: [ExportLane] = [video] + sounds
        let stallLimit = stallLimit
        do {
            // When one lane fails, the group stops the others and waits for them before the writer is cancelled. A
            // stall ends every lane at once instead, without waiting for the queue a stuck read holds.
            try await withThrowingTaskGroup(of: Void.self) { group in
                for lane in lanes {
                    group.addTask { try await lane.pump() }
                }
                group.addTask { try await watch.stop(lanes, after: stallLimit) }
                for _ in lanes {
                    try await group.next()
                }
                group.cancelAll()
            }
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }
        if reader.status == .failed { throw Failure.reader(reader.error?.localizedDescription ?? "unknown") }
        writer.endSession(
            atSourceTime: CMTime(value: RecordingExporter.onClock(end), timescale: RecordingExporter.videoClock))
        // Not `await writer.finishWriting()`: the completion thunk Swift makes for it replaces the one
        // AVAssetExportSession's async export resumes through, and that export then crashes when it finishes.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            writer.finishWriting { done.resume() }
        }
        guard writer.status == .completed else {
            throw Failure.writer(writer.error?.localizedDescription ?? "did not finish")
        }
        progress(1)
    }
}
