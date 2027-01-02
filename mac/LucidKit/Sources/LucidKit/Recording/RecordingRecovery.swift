import Foundation

/// `in-progress.json`: what a recording folder needs to be saved if Lucid quits before the
/// recording is. Written when the recording starts and removed once recording.json is written.
public struct RecordingSession: Codable, Sendable, Equatable {
    public static let fileName = "in-progress.json"
    /// Disk space held while recording and freed when saving starts, so recording.json,
    /// cursor.json and keyframes.webp still fit after the video has filled the disk.
    public static let reserveFile = "space-reserve"
    public static let reserveBytes = 16 << 20

    public var createdAt: Date
    public var target: RecordingManifest.Target
    /// The options recording.mp4 is written with.
    public var options: RecordingWriter.Options
    /// The camera recorded beside the screen into camera.mp4, when it is.
    public var camera: Camera?

    /// The camera's name and the options camera.mp4 is written with.
    public struct Camera: Codable, Sendable, Equatable {
        public var device: String
        public var options: RecordingWriter.Options

        public init(device: String, options: RecordingWriter.Options) {
            self.device = device
            self.options = options
        }
    }

    public init(
        createdAt: Date, target: RecordingManifest.Target, options: RecordingWriter.Options, camera: Camera? = nil
    ) {
        self.createdAt = createdAt
        self.target = target
        self.options = options
        self.camera = camera
    }

    /// Marks `folder` as holding a recording in progress and sets disk space aside for saving it.
    /// A disk too full for the reserve records without one.
    public func start(in folder: URL, reserving bytes: Int = RecordingSession.reserveBytes) throws {
        try RecordingManifest.encoder().encode(self).write(to: folder.appending(path: Self.fileName), options: .atomic)
        // Written out rather than truncated to size, so the blocks are really taken.
        try? Data(count: bytes).write(to: folder.appending(path: Self.reserveFile))
    }

    static func read(from folder: URL) -> RecordingSession? {
        guard let data = try? Data(contentsOf: folder.appending(path: fileName)) else { return nil }
        return try? RecordingManifest.decoder().decode(RecordingSession.self, from: data)
    }
}

/// Saves recordings that Lucid quit before saving: their video, and camera.mp4 when the camera
/// was recorded beside the screen, is a fragmented MP4 that plays up to its last whole fragment,
/// so it is packaged like any recording that stopped early.
public enum RecordingRecovery {
    public static let quitMessage = "Lucid quit before this recording was saved. What reached the disk is kept."

    /// Recovers each of `folders` and returns the ones now listed in the library. A folder whose
    /// video holds nothing playable is removed; one that still cannot be saved is left for the
    /// next try.
    @discardableResult
    public static func recover(_ folders: [URL]) async -> [URL] {
        var recovered: [URL] = []
        for folder in folders {
            guard let session = RecordingSession.read(from: folder) else { continue }
            // A full disk may have stopped the writers just before Lucid quit.
            for file in [RecordingPackager.videoFile, RecordingPackager.cameraFile] {
                RecordingWriter.dropIncompleteFragments(folder.appending(path: file))
            }
            let input = RecordingPackager.Input(
                folder: folder, createdAt: session.createdAt, target: session.target, options: session.options,
                camera: session.camera.map { .init(device: $0.device, options: $0.options, result: nil) },
                stoppedEarly: quitMessage)
            if (try? await RecordingPackager.save(input)) != nil { recovered.append(folder) }
        }
        return recovered
    }
}

extension RecordingRecovery {
    /// What making a saved recording fast start came to.
    public enum FastStartOutcome: Sendable, Equatable {
        /// Its files are fast start and recording.json says so.
        case fastStart
        /// Its disk lacks room for a copy, or for recording.json; worth another try once space frees.
        case waitingForSpace
        /// The copy could not be made with room to spare, or the folder holds no readable recording.
        case failed
    }

    /// Makes fast start a recording saved fragmented because its disk had no room for the
    /// fast-start copy: recording.mp4, and camera.mp4 beside it, when recording.json marks them not
    /// fast start. Each is copied with the passthrough export that saving uses and replaces the
    /// original only once the copy is complete. A copy starts only when the disk has room for it
    /// and `RecordingSession.reserveBytes` more, so a still-full disk is not filled again.
    public static func finishFastStart(in folder: URL) async -> FastStartOutcome {
        let manifestURL = folder.appending(path: RecordingManifest.fileName)
        guard let data = try? Data(contentsOf: manifestURL),
            var manifest = try? RecordingManifest.decoder().decode(RecordingManifest.self, from: data)
        else { return .failed }
        let before = manifest
        var results: [FastStartOutcome] = []
        if !manifest.video.fastStart {
            let video = folder.appending(path: manifest.video.file)
            results.append(await makeFastStart(video, copyName: RecordingPackager.fastStartFile))
            manifest.video.fastStart = results.last == .fastStart
        }
        if let camera = manifest.camera, !camera.fastStart {
            let file = folder.appending(path: camera.file)
            results.append(await makeFastStart(file, copyName: RecordingPackager.cameraFastStartFile))
            manifest.camera?.fastStart = results.last == .fastStart
        }
        let outcome: FastStartOutcome =
            results.contains(.waitingForSpace) ? .waitingForSpace : results.contains(.failed) ? .failed : .fastStart
        guard manifest != before else { return outcome }
        do {
            try RecordingManifest.encoder().encode(manifest).write(to: manifestURL, options: .atomic)
        } catch {
            // The files are fast start already; the next try only writes recording.json.
            return .waitingForSpace
        }
        return outcome
    }

    private static func makeFastStart(_ video: URL, copyName: String) async -> FastStartOutcome {
        func isFastStart() -> Bool { (try? MP4Boxes.isFastStart(video) && !MP4Boxes.isFragmented(video)) == true }
        if isFastStart() { return .fastStart }
        guard let size = try? video.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return .failed }
        let free = try? video.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityKey])
            .volumeAvailableCapacity
        if let free, free < size + RecordingSession.reserveBytes { return .waitingForSpace }
        await RecordingPackager.makeFastStart(video, copyName: copyName)
        return isFastStart() ? .fastStart : .failed
    }
}
