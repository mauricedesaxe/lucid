import AVFoundation
import CoreGraphics
import Foundation

/// Turns a finished recording.mp4 into the files the studio and sharing read: audio.m4a,
/// keyframes.webp, cursor.json and recording.json, all in the recording's folder. A recording
/// with the camera beside the screen also has camera.mp4, written while recording.
public enum RecordingPackager {
    public static let videoFile = "recording.mp4"
    public static let audioFile = "audio.m4a"
    public static let keyframesFile = "keyframes.webp"
    public static let cursorFile = "cursor.json"
    public static let cameraFile = "camera.mp4"

    public enum Failure: Error, Equatable, LocalizedError {
        case audioExport(String)

        public var errorDescription: String? {
            switch self {
            case .audioExport(let reason): "Lucid could not save audio.m4a: \(reason)"
            }
        }
    }

    public struct Input: Sendable {
        public var folder: URL
        public var createdAt: Date
        public var target: RecordingManifest.Target
        public var options: RecordingWriter.Options
        public var result: RecordingWriter.Result
        /// nil for a camera-only recording.
        public var cursor: CursorTrack?
        /// The camera beside the screen, when it was recorded.
        public var camera: CameraFile?
        /// Why capture ended before the person stopped it, when it did.
        public var stoppedEarly: String?

        public init(
            folder: URL, createdAt: Date, target: RecordingManifest.Target, options: RecordingWriter.Options,
            result: RecordingWriter.Result, cursor: CursorTrack?, camera: CameraFile? = nil, stoppedEarly: String? = nil
        ) {
            self.camera = camera
            self.stoppedEarly = stoppedEarly
            self.folder = folder
            self.createdAt = createdAt
            self.target = target
            self.options = options
            self.result = result
            self.cursor = cursor
        }
    }

    /// camera.mp4 as its writer finished it, or why it could not.
    public struct CameraFile: Sendable {
        public var device: String
        public var options: RecordingWriter.Options
        public var result: Swift.Result<RecordingWriter.Result, any Error>

        public init(device: String, options: RecordingWriter.Options, result: Swift.Result<RecordingWriter.Result, any Error>) {
            self.device = device
            self.options = options
            self.result = result
        }
    }

    /// Writes every file it can. A file that cannot be made is left out of recording.json and
    /// named in its `missing` list, so the library still lists and plays the video; only failing
    /// to write recording.json itself throws.
    @discardableResult
    public static func package(_ input: Input) async throws -> RecordingManifest {
        let video = input.folder.appending(path: videoFile)
        let asset = AVURLAsset(url: video)
        var missing: [String] = []
        func attempt<T>(_ file: String, _ make: () async throws -> T) async -> T? {
            do { return try await make() } catch {
                missing.append("\(file): \(RecordingController.message(for: error))")
                return nil
            }
        }
        let fastStart = await attempt(videoFile) { try MP4Boxes.isFastStart(video) } ?? false
        let audio = await attempt(audioFile) { try await exportAudio(from: asset, to: input.folder.appending(path: audioFile)) } ?? false
        let keyframes = await attempt(keyframesFile) {
            try await writeKeyframes(
                from: asset, duration: input.result.duration.seconds, to: input.folder.appending(path: keyframesFile))
        } ?? nil
        var cursorSaved = false
        if let cursor = input.cursor {
            cursorSaved = await attempt(cursorFile) {
                try RecordingManifest.encoder().encode(cursor).write(to: input.folder.appending(path: cursorFile))
                return true
            } ?? false
        }
        var camera: RecordingManifest.Camera?
        if let file = input.camera {
            camera = await attempt(cameraFile) {
                let result = try file.result.get()
                return RecordingManifest.Camera(
                    file: cameraFile, device: file.device, width: file.options.size.width, height: file.options.size.height,
                    frameRate: file.options.frameRate, codec: "h264",
                    fastStart: try MP4Boxes.isFastStart(input.folder.appending(path: cameraFile)), frames: result.counts)
            }
        }

        let manifest = RecordingManifest(
            createdAt: input.createdAt,
            target: input.target,
            duration: input.result.duration.seconds,
            video: .init(
                file: videoFile, width: input.options.size.width, height: input.options.size.height,
                frameRate: input.options.frameRate, codec: "h264", fastStart: fastStart),
            audio: audio ? .init(file: audioFile, tracks: input.result.audioTracks) : nil,
            keyframes: keyframes,
            cursor: cursorSaved ? cursorFile : nil,
            camera: camera,
            frames: input.result.counts,
            pointerInVideo: false,
            stoppedEarly: input.stoppedEarly,
            missing: missing)
        try RecordingManifest.encoder().encode(manifest).write(to: input.folder.appending(path: RecordingManifest.fileName))
        return manifest
    }

    /// Mixes every audio track into one fast-start M4A; false when the recording has no audio.
    static func exportAudio(from asset: AVURLAsset, to url: URL) async throws -> Bool {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { return false }
        let composition = AVMutableComposition()
        for track in tracks {
            let range = try await track.load(.timeRange)
            let lane = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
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

    /// Up to 100 stills spread evenly through the recording, at most one every 2 seconds, in
    /// one grid of tiles that fit 320 by 320 pixels.
    static func writeKeyframes(from asset: AVURLAsset, duration: Double, to url: URL) async throws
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

        var images: [CGImage] = []
        for time in times {
            images.append(try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image)
        }
        guard let first = images.first else { return nil }
        let columns = min(10, images.count)
        let rows = (images.count + columns - 1) / columns
        let tile = (width: first.width, height: first.height)
        guard let context = CGContext(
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
        try WebP.encode(sheet).write(to: url)
        return .init(file: keyframesFile, columns: columns, tileWidth: tile.width, tileHeight: tile.height, times: times)
    }
}
