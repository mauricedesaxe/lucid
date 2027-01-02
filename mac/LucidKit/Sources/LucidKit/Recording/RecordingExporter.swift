import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation

/// Writes the export folder, the recording meant for sharing: `export.mp4`, its sound alone as `audio.m4a`,
/// `keyframes.webp` taken from its frames, `annotations.json` with the marks on its clock and `export.json` saying
/// what it holds. Export MP4 in the studio gives a size and a frame rate: `export.mp4` then plays the studio edit
/// (project.json) on a fixed grid of frames at that rate, trimmed and cut parts left out and sped-up sections faster,
/// each frame drawn by a `StudioScene` with every mask shown at any moment it is on screen for burned into the
/// recorded picture first, the picture cropped, zoomed and framed as the edit says, the other marks and the pointer
/// over it and the camera in its place. With no frame rate given (`ExportSettings.recording`), the grid takes the
/// recording's own rate, as recording.json gives it or its video track's rounded. recording.mp4 stays the untouched
/// original on this Mac.
public enum RecordingExporter {
    /// The folder, beside recording.mp4, that holds the export.
    public static let exportFolder = "export"
    public static let videoName = "export.mp4"
    /// export.mp4, inside the export folder.
    public static let exportFile = "\(exportFolder)/\(videoName)"
    /// Where the export is written until it is complete, so a failed or stopped export leaves no export folder.
    static let partialFolder = "export.partial"
    static let partialFile = "\(partialFolder)/\(videoName)"
    /// Where earlier versions of Lucid put export.mp4, removed with the export folder.
    static let olderExportFile = "export.mp4"
    /// How long an export may write nothing before it counts as stalled: AVFoundation's sped-up sound reader
    /// sometimes never returns a sample, mostly under heavy load.
    static let stallLimit: Duration = .seconds(30)
    /// Reads a sound output's next sample; nil once it has no more.
    typealias SoundRead = @Sendable (AVAssetReaderOutput) -> CMSampleBuffer?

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

    /// Exports the recording in `folder` to the export folder beside it, as `settings` say, and returns the URL of
    /// its export.mp4. `wallpaper` is what the wallpaper background blurs. `progress` hears the share of the video
    /// written so far, from 0 to 1, from a background queue. Cancelling the task stops the export and leaves no
    /// export folder.
    @discardableResult
    public static func export(
        folder: URL, settings: ExportSettings = .recording, wallpaper: CGImage? = nil,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> URL {
        try await export(
            folder: folder, settings: settings, wallpaper: wallpaper, progress: progress, stallLimit: stallLimit
        ) { $0.copyNextSampleBuffer() }
    }

    /// Exports as above, trying once more when the first try stalls, writing nothing for `stallLimit`; each sound
    /// sample is read with `readSound`.
    static func export(
        folder: URL, settings: ExportSettings = .recording, wallpaper: CGImage? = nil,
        progress: @escaping @Sendable (Double) -> Void, stallLimit: Duration, readSound: @escaping SoundRead
    ) async throws -> URL {
        let annotations = try marks(in: folder)
        let source = AVURLAsset(url: folder.appending(path: RecordingPackager.videoFile))
        let duration = try await length(of: source)
        let project = try project(in: folder, duration: duration)
        let edit = project?.edit ?? .none
        let frames = StudioFrames(edit: edit, track: CursorTrack.read(in: folder), duration: duration)
        let manifest = manifest(in: folder)
        let cameraURL = manifest?.camera.map { folder.appending(path: $0.file) }
        let camera = cameraURL.map { _ in edit.camera ?? .standard }
        guard let track = try await source.loadTracks(withMediaType: .video).first else { throw Failure.noVideo }
        let natural = try await track.load(.naturalSize)
        let canvas = StudioCanvas(
            picture: PixelSize(width: Int(natural.width), height: Int(natural.height)), style: edit.frame,
            camera: camera, resolution: settings.resolution)
        let working = folder.appending(path: partialFolder)
        let partial = folder.appending(path: partialFile)
        try? FileManager.default.removeItem(at: working)
        let map = StudioTimeMap(edit: edit, duration: duration)
        let marks = annotations.map(map.mapped)
        // A frame rate the export is not given is the recording's own, rounded: recording.json's, or its track's.
        let nominal = Int(try await track.load(.nominalFrameRate).rounded())
        let rate =
            settings.frameRate ?? manifest.map(\.video.frameRate).flatMap { $0 > 0 ? $0 : nil } ?? max(1, nominal)
        do {
            let scene = StudioScene(
                map: map, marks: marks, frames: frames, canvas: canvas, camera: camera, wallpaper: wallpaper,
                frameRate: rate)
            let job = RenditionJob(
                screen: source, camera: cameraURL.map { AVURLAsset(url: $0) }, scene: scene, frameRate: rate,
                destination: partial, stallLimit: stallLimit, readSound: readSound, progress: progress)
            do {
                try FileManager.default.createDirectory(at: working, withIntermediateDirectories: true)
                try await job.run()
            } catch Failure.stalled {
                try? FileManager.default.removeItem(at: working)
                try FileManager.default.createDirectory(at: working, withIntermediateDirectories: true)
                try await job.run()
            }
            try Task.checkCancellation()
            try await package(
                partial, in: working, canvas: canvas, frameRate: rate, revision: project?.current ?? 0,
                marks: marks
                    ?? RecordingAnnotations(
                        video: AnnotatedVideo(
                            name: RecordingPackager.videoFile, width: Int(natural.width),
                            height: Int(natural.height))))
            try Task.checkCancellation()
            removeExport(in: folder)
            try FileManager.default.moveItem(at: working, to: folder.appending(path: exportFolder))
        } catch {
            try? FileManager.default.removeItem(at: working)
            throw error
        }
        return folder.appending(path: exportFile)
    }

    /// Writes audio.m4a, keyframes.webp, annotations.json and export.json beside the finished `video` in `working`.
    private static func package(
        _ video: URL, in working: URL, canvas: StudioCanvas, frameRate: Int, revision: Int,
        marks: RecordingAnnotations
    ) async throws {
        let asset = AVURLAsset(url: video)
        let length = try await length(of: asset)
        let hasAudio = try await RecordingPackager.exportAudio(
            from: asset, to: working.appending(path: RecordingPackager.audioFile))
        try Task.checkCancellation()
        // The frames are already redacted and marked, so nothing more is drawn on the keyframes.
        let keyframes = try await RecordingPackager.writeKeyframes(
            from: asset, duration: length, annotations: nil,
            to: working.appending(path: RecordingPackager.keyframesFile))
        try marks.write(in: working)
        let size = try await asset.loadTracks(withMediaType: .video).first?.load(.naturalSize) ?? .zero
        let manifest = ExportManifest(
            revision: revision, duration: length,
            video: .init(
                file: videoName, width: Int(size.width), height: Int(size.height), frameRate: frameRate,
                fastStart: (try? MP4Boxes.isFastStart(video)) == true),
            audio: hasAudio ? RecordingPackager.audioFile : nil, keyframes: keyframes,
            annotations: RecordingAnnotations.fileName)
        try manifest.write(in: working)
    }

    /// The studio edit saved in `folder` for a recording `duration` seconds long, or nil when it has no
    /// project.json; throws when the file cannot be read or leaves almost nothing of the recording.
    static func project(in folder: URL, duration: Double) throws -> StudioProject? {
        do {
            let project = try StudioProject.read(in: folder)
            try project?.checkLengths(duration: duration)
            return project
        } catch {
            throw Failure.projectUnreadable(error.localizedDescription)
        }
    }

    /// recording.json in `folder`, or nil when it has none or it cannot be read.
    static func manifest(in folder: URL) -> RecordingManifest? {
        guard let data = try? Data(contentsOf: folder.appending(path: RecordingManifest.fileName)) else { return nil }
        return try? RecordingManifest.decoder().decode(RecordingManifest.self, from: data)
    }

    /// Seconds from the start of `asset` to the end of its picture or sound, whichever is later.
    static func length(of asset: AVAsset) async throws -> Double {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.noVideo }
        let range = try await track.load(.timeRange)
        return max(range.end, try await asset.load(.duration)).seconds
    }

    /// Removes an export made before the marks changed, so no file meant for sharing misses a newer mask.
    public static func removeExport(in folder: URL) {
        try? FileManager.default.removeItem(at: folder.appending(path: exportFolder))
        try? FileManager.default.removeItem(at: folder.appending(path: olderExportFile))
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
}
