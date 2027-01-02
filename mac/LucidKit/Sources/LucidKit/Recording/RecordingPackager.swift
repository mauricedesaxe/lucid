import AVFoundation
import CoreGraphics
import Foundation

/// Turns a recording.mp4 into the files the studio and sharing read: a fast-start
/// recording.mp4, audio.m4a, keyframes.webp, cursor.json and recording.json, all in the
/// recording's folder. A recording with the camera beside the screen also has camera.mp4,
/// written while recording and made fast start here too.
public enum RecordingPackager {
    public static let videoFile = "recording.mp4"
    public static let audioFile = "audio.m4a"
    public static let keyframesFile = "keyframes.webp"
    public static let cursorFile = "cursor.json"
    public static let cameraFile = "camera.mp4"
    /// Where the fast-start copy of recording.mp4 is made before it replaces the original.
    static let fastStartFile = "recording.fast-start.mp4"
    /// The same for camera.mp4.
    static let cameraFastStartFile = "camera.fast-start.mp4"

    public enum Failure: Error, Equatable, LocalizedError {
        case audioExport(String)
        case nothingRecorded

        public var errorDescription: String? {
            switch self {
            case .audioExport(let reason): "Lucid could not save audio.m4a: \(reason)"
            case .nothingRecorded: "Nothing was recorded."
            }
        }
    }

    public struct Input: Sendable {
        public var folder: URL
        public var createdAt: Date
        public var target: RecordingManifest.Target
        public var options: RecordingWriter.Options
        /// Seconds of recording time; nil reads it from the video, as when the writer stopped
        /// early and the file is shorter than the clock.
        public var duration: Double?
        /// Audio tracks in the video; nil reads them from the video.
        public var audioTracks: [MediaTrack]?
        public var counts: FrameCounts?
        /// The pointer track; nil for a camera-only recording, or when Lucid quit before it
        /// was saved.
        public var cursor: CursorTrack?
        /// The camera beside the screen, when it was recorded.
        public var camera: CameraFile?
        /// Why capture ended before the person stopped it, when it did.
        public var stoppedEarly: String?

        /// A recording the writer handed back, whole or stopped early.
        public init(
            folder: URL, createdAt: Date, target: RecordingManifest.Target, options: RecordingWriter.Options,
            result: RecordingWriter.Result, cursor: CursorTrack?, camera: CameraFile? = nil, stoppedEarly: String? = nil
        ) {
            self.init(
                folder: folder, createdAt: createdAt, target: target, options: options, camera: camera,
                stoppedEarly: stoppedEarly)
            duration = result.failure == nil ? result.duration.seconds : nil
            audioTracks = result.failure == nil ? result.audioTracks : nil
            counts = result.counts
            self.cursor = cursor
        }

        /// A recording known only by its folder, as after Lucid quit while recording.
        public init(
            folder: URL, createdAt: Date, target: RecordingManifest.Target, options: RecordingWriter.Options,
            camera: CameraFile? = nil, stoppedEarly: String?
        ) {
            self.camera = camera
            self.folder = folder
            self.createdAt = createdAt
            self.target = target
            self.options = options
            self.stoppedEarly = stoppedEarly
        }
    }

    /// camera.mp4 as its writer finished it, or why it could not.
    public struct CameraFile: Sendable {
        public var device: String
        public var options: RecordingWriter.Options
        /// nil when Lucid quit before the camera's writer finished.
        public var result: Swift.Result<RecordingWriter.Result, any Error>?

        public init(
            device: String, options: RecordingWriter.Options, result: Swift.Result<RecordingWriter.Result, any Error>?
        ) {
            self.device = device
            self.options = options
            self.result = result
        }
    }

    /// Saves a recording to the library, however it ended: frees the disk space set aside for
    /// saving, packages whatever the video holds and clears the in-progress mark. A folder whose
    /// video holds nothing playable is removed and `Failure.nothingRecorded` thrown. When
    /// recording.json itself cannot be written the folder is kept, still marked in progress, so
    /// `RecordingRecovery` can save it later.
    @discardableResult
    public static func save(_ input: Input) async throws -> RecordingManifest {
        let folder = input.folder
        for file in [RecordingSession.reserveFile, fastStartFile, cameraFastStartFile] {
            try? FileManager.default.removeItem(at: folder.appending(path: file))
        }
        guard await hasPlayableVideo(folder.appending(path: videoFile)) else {
            try? FileManager.default.removeItem(at: folder)
            throw Failure.nothingRecorded
        }
        let manifest = try await package(input)
        try? FileManager.default.removeItem(at: folder.appending(path: RecordingSession.fileName))
        return manifest
    }

    /// True when the file opens with a video track holding at least one frame.
    public static func hasPlayableVideo(_ url: URL) async -> Bool {
        guard FileManager.default.fileExists(atPath: url.path),
            let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
            let range = try? await track.load(.timeRange)
        else { return false }
        return range.duration > .zero
    }

    /// Writes every file it can. A file that cannot be made is left out of recording.json and
    /// named in its `missing` list, so the library still lists and plays the video; only failing
    /// to write recording.json itself throws.
    @discardableResult
    public static func package(_ input: Input) async throws -> RecordingManifest {
        let video = input.folder.appending(path: videoFile)
        var missing: [String] = []
        func attempt<T>(_ file: String, _ make: () async throws -> T) async -> T? {
            do { return try await make() } catch {
                // A file cut short by a full disk is removed, so the space goes to the next one.
                if file != videoFile { try? FileManager.default.removeItem(at: input.folder.appending(path: file)) }
                missing.append("\(file): \(RecordingController.message(for: error))")
                return nil
            }
        }
        await makeFastStart(video)
        let fastStart =
            await attempt(videoFile) { try MP4Boxes.isFastStart(video) && !MP4Boxes.isFragmented(video) } ?? false
        let asset = AVURLAsset(url: video)
        var duration = input.duration ?? 0
        if input.duration == nil, let length = try? await asset.load(.duration), length.isNumeric {
            duration = length.seconds
        }
        var audioTracks = input.audioTracks ?? []
        if input.audioTracks == nil { audioTracks = await audioTracksIn(asset, options: input.options) }
        let audio =
            await attempt(audioFile) { try await exportAudio(from: asset, to: input.folder.appending(path: audioFile)) }
            ?? false
        // Keyframes are meant for sharing, so they are made only once the recording's masks are known.
        let keyframes =
            await attempt(keyframesFile) {
                try await writeKeyframes(
                    from: asset, duration: duration, annotations: try RecordingExporter.marks(in: input.folder),
                    to: input.folder.appending(path: keyframesFile))
            } ?? nil
        var cursorSaved = false
        if let cursor = input.cursor {
            cursorSaved =
                await attempt(cursorFile) {
                    try RecordingManifest.encoder().encode(cursor).write(to: input.folder.appending(path: cursorFile))
                    return true
                } ?? false
        } else if input.target.kind != .camera {
            missing.append("\(cursorFile): Lucid quit before the pointer track was saved.")
        }
        var camera: RecordingManifest.Camera?
        if let file = input.camera {
            let url = input.folder.appending(path: cameraFile)
            camera = await attempt(cameraFile) {
                // A camera writer that stopped early still leaves the fragments it wrote.
                await makeFastStart(url, copyName: cameraFastStartFile)
                guard await hasPlayableVideo(url) else { throw Failure.nothingRecorded }
                return RecordingManifest.Camera(
                    file: cameraFile, device: file.device, width: file.options.size.width,
                    height: file.options.size.height,
                    frameRate: file.options.frameRate, codec: "h264",
                    fastStart: try MP4Boxes.isFastStart(url) && !MP4Boxes.isFragmented(url),
                    frames: try? file.result?.get().counts)
            }
        }

        let manifest = RecordingManifest(
            createdAt: input.createdAt,
            target: input.target,
            duration: duration,
            video: .init(
                file: videoFile, width: input.options.size.width, height: input.options.size.height,
                frameRate: input.options.frameRate, codec: "h264", fastStart: fastStart),
            audio: audio ? .init(file: audioFile, tracks: audioTracks) : nil,
            keyframes: keyframes,
            cursor: cursorSaved ? cursorFile : nil,
            camera: camera,
            frames: input.counts,
            pointerInVideo: false,
            stoppedEarly: input.stoppedEarly,
            missing: missing)
        // Atomic, so a write that fails on a full disk or is cut short by a quit leaves no
        // recording.json, and the folder stays marked in progress for recovery.
        try RecordingManifest.encoder().encode(manifest).write(
            to: input.folder.appending(path: RecordingManifest.fileName), options: .atomic)
        return manifest
    }

    /// Rewrites a video with its index first, as a fragmented or unfinished file needs. The
    /// original stays in place until the copy, `copyName` beside it, is complete, so a full disk
    /// or a quit during the copy loses nothing.
    static func makeFastStart(_ video: URL, copyName: String = fastStartFile) async {
        if (try? MP4Boxes.isFastStart(video) && !MP4Boxes.isFragmented(video)) == true { return }
        let copy = video.deletingLastPathComponent().appending(path: copyName)
        try? FileManager.default.removeItem(at: copy)
        guard
            let export = AVAssetExportSession(asset: AVURLAsset(url: video), presetName: AVAssetExportPresetPassthrough)
        else { return }
        export.shouldOptimizeForNetworkUse = true
        do {
            try await export.export(to: copy, as: .mp4)
            _ = try FileManager.default.replaceItemAt(video, withItemAt: copy)
        } catch {
            try? FileManager.default.removeItem(at: copy)
        }
    }

    /// The audio tracks a video holds, in the order the writer adds them: system audio, then the
    /// microphone, each only when it was on and has sound in the file.
    static func audioTracksIn(_ asset: AVURLAsset, options: RecordingWriter.Options) async -> [MediaTrack] {
        let recorded = [(MediaTrack.systemAudio, options.systemAudio), (.microphone, options.microphone)]
            .filter(\.1).map(\.0)
        let tracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        var kept: [MediaTrack] = []
        for (kind, track) in zip(recorded, tracks) {
            if let range = try? await track.load(.timeRange), range.duration > .zero { kept.append(kind) }
        }
        return kept
    }

    /// Mixes every audio track into one fast-start M4A; false when the recording has no audio.
    static func exportAudio(from asset: AVURLAsset, to url: URL) async throws -> Bool {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { return false }
        let composition = AVMutableComposition()
        for track in tracks {
            let range = try await track.load(.timeRange)
            let lane = composition.addMutableTrack(
                withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            try lane?.insertTimeRange(range, of: track, at: range.start)
        }
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw Failure.audioExport("no M4A export session")
        }
        export.shouldOptimizeForNetworkUse = true
        try? FileManager.default.removeItem(at: url)
        do {
            try await export.export(to: url, as: .m4a)
        } catch {
            throw Failure.audioExport(error.localizedDescription)
        }
        return true
    }

    /// Makes keyframes.webp again from the marks saved now, as after a mask is added or removed,
    /// and records the result in recording.json. When they cannot be made, the old sheet is
    /// removed rather than kept without the new mask, and recording.json names it missing.
    @discardableResult
    public static func rewriteKeyframes(in folder: URL) async throws -> RecordingManifest {
        let manifestURL = folder.appending(path: RecordingManifest.fileName)
        var manifest = try RecordingManifest.decoder().decode(
            RecordingManifest.self, from: Data(contentsOf: manifestURL))
        let url = folder.appending(path: keyframesFile)
        manifest.missing.removeAll { $0.hasPrefix("\(keyframesFile): ") }
        do {
            manifest.keyframes = try await writeKeyframes(
                from: AVURLAsset(url: folder.appending(path: manifest.video.file)), duration: manifest.duration,
                annotations: try RecordingExporter.marks(in: folder), to: url)
        } catch {
            try? FileManager.default.removeItem(at: url)
            manifest.keyframes = nil
            manifest.missing.append("\(keyframesFile): \(RecordingController.message(for: error))")
        }
        try RecordingManifest.encoder().encode(manifest).write(to: manifestURL, options: .atomic)
        return manifest
    }

    /// Up to 100 stills spread evenly through the recording, at most one every 2 seconds, in
    /// one grid of tiles that fit 320 by 320 pixels. Each still has the marks shown at its time
    /// burned in, masks first, as export.mp4 has them.
    static func writeKeyframes(
        from asset: AVURLAsset, duration: Double, annotations: RecordingAnnotations?, to url: URL
    ) async throws
        -> RecordingManifest.Keyframes?
    {
        guard duration > 0 else { return nil }
        let count = min(100, max(1, Int(duration / 2)))
        let times = (0..<count).map { (Double($0) + 0.5) * duration / Double(count) }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 320)
        let tolerance = CMTime(value: 1, timescale: 10)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        let frameLength = await frameDuration(of: asset)
        var images: [CGImage] = []
        for time in times {
            let (image, actual) = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600))
            let marks = annotations?.marks(atStill: time, frameAt: actual.seconds, frameLength: frameLength) ?? []
            guard let redacted = StillMarkRenderer.burn(marks, into: image) else { throw WebP.Failure.cannotDraw }
            images.append(redacted.image)
        }
        guard let first = images.first else { return nil }
        let columns = min(10, images.count)
        let rows = (images.count + columns - 1) / columns
        let tile = (width: first.width, height: first.height)
        guard
            let context = CGContext(
                data: nil, width: tile.width * columns, height: tile.height * rows, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw WebP.Failure.cannotDraw }
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        for (index, image) in images.enumerated() {
            let row = index / columns
            let column = index % columns
            // Core Graphics counts rows from the bottom.
            let y = (rows - 1 - row) * tile.height
            context.draw(image, in: CGRect(x: column * tile.width, y: y, width: tile.width, height: tile.height))
        }
        guard let sheet = context.makeImage() else { throw WebP.Failure.cannotDraw }
        try WebP.encode(sheet).write(to: url, options: .atomic)
        return .init(
            file: keyframesFile, columns: columns, tileWidth: tile.width, tileHeight: tile.height, times: times)
    }

    /// How long one frame lasts at the video's nominal rate; a thirtieth of a second when unknown.
    static func frameDuration(of asset: AVURLAsset) async -> Double {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
            let rate = try? await track.load(.nominalFrameRate), rate > 0
        else { return 1.0 / 30 }
        return 1 / Double(rate)
    }
}
