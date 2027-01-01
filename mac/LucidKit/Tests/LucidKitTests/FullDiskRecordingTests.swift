import AVFoundation
import CoreMedia
import Foundation
import Testing

@testable import LucidKit

/// Part of the fixture's suite, so this recording never competes with it for the encoder and disk.
extension RecordingFixtureTests {
    /// A recording that ends on a full disk keeps what reached the disk, is listed in the library and
    /// is made fast start once space frees.
    @Suite struct FullDiskRecordingTests {
        /// The writer runs out of disk partway through. The video still plays up to its last whole
        /// fragment and the recording is saved, stopped early, in the library on that same full disk,
        /// fragmented, since there is no room for the fast-start copy. Lucid's next open waits while
        /// the disk stays full and makes it fast start once space frees.
        @Test(.timeLimit(.minutes(1))) func aFullDiskKeepsWhatWasRecordedAndListsIt() async throws {
            let disk = try DiskImage(megabytes: 64)
            defer { disk.detach() }
            let library = RecordingLibrary(root: disk.mountPoint.appending(path: "Library"))
            let folder = try library.newRecordingFolder(at: Date())
            let options = RecordingWriter.Options(
                size: CaptureSize(width: 640, height: 360), frameRate: 60, systemAudio: true, microphone: false)
            let session = RecordingSession(
                createdAt: Date(), target: .init(kind: .display, name: "Full disk"), options: options)
            try session.start(in: folder, reserving: 1 << 20)
            #expect(FileManager.default.fileExists(atPath: folder.appending(path: RecordingSession.reserveFile).path))
            try disk.fill(leaving: 12_000_000)

            let (result, recorded) = try await Self.recordUntilTheDiskFills(
                into: folder.appending(path: RecordingPackager.videoFile), options: options)
            let failure = try #require(result.failure)
            print("writer failed after \(recorded) s: \(failure.localizedDescription)")

            let reason = RecordingController.message(for: failure)
            let manifest = try await RecordingPackager.save(
                .init(
                    folder: folder, createdAt: session.createdAt, target: session.target, options: options,
                    result: result,
                    cursor: CursorEvents().track(
                        timeline: result.timeline, sources: result.sources, typingAvailable: false),
                    stoppedEarly: reason))

            #expect(library.recordings().map(\.folder.lastPathComponent) == [folder.lastPathComponent])
            #expect(library.interruptedFolders().isEmpty)
            #expect(manifest.stoppedEarly == reason)
            #expect(manifest.audio != nil && manifest.missing.isEmpty, "\(manifest.missing)")
            let video = AVURLAsset(url: folder.appending(path: RecordingPackager.videoFile))
            let track = try #require(try await video.loadTracks(withMediaType: .video).first)
            let kept = try await track.load(.timeRange).duration.seconds
            print("kept \(kept) s of video; recording.json says \(manifest.duration) s")
            // Fragments end every second; the one being written when the disk filled, and at most one
            // more the encoder still held, are lost.
            #expect(kept >= recorded - 2 * CMTimeGetSeconds(RecordingWriter.fragmentInterval))
            #expect(abs(manifest.duration - (try await video.load(.duration).seconds)) < 0.001)
            for file in [RecordingSession.fileName, RecordingSession.reserveFile, RecordingPackager.fastStartFile] {
                #expect(
                    !FileManager.default.fileExists(atPath: folder.appending(path: file).path), "\(file) left behind")
            }

            let videoURL = folder.appending(path: RecordingPackager.videoFile)
            let copy = folder.appending(path: RecordingPackager.fastStartFile)
            #expect(try !manifest.video.fastStart && MP4Boxes.isFragmented(videoURL))
            let fragmented = try Data(contentsOf: videoURL)
            #expect(await RecordingRecovery.finishFastStart(in: folder) == .waitingForSpace)
            // Lucid opens again with the disk still full, then the disk is freed.
            let pass = Task { @MainActor in
                await RecordingController(library: library).finishFastStart(retryingEvery: .milliseconds(100))
            }
            try await Task.sleep(for: .milliseconds(500))
            #expect(try Data(contentsOf: videoURL) == fragmented && !FileManager.default.fileExists(atPath: copy.path))
            let saved = try #require(library.recordings().first).manifest
            #expect(!saved.video.fastStart)
            print("disk still full: recording.mp4 unchanged, \(fragmented.count) bytes, fragmented")
            try disk.emptyFiller()
            await pass.value

            let converted = try #require(library.recordings().first).manifest
            var expected = saved
            expected.video.fastStart = true
            #expect(converted == expected)
            #expect(try MP4Boxes.isFastStart(videoURL) && !MP4Boxes.isFragmented(videoURL))
            #expect(!FileManager.default.fileExists(atPath: copy.path))
            let plays = try await RecordingRecoveryTests.videoDuration(videoURL)
            print(
                "space freed: recording.mp4 fast start, \(try Data(contentsOf: videoURL).count) bytes, plays \(plays) s"
            )
            #expect(abs(plays - kept) < RecordingFixtureTests.frame)
        }

        // MARK: - Helpers

        /// Records noise and system audio into `url` until the writer fails, and returns its result and
        /// how many seconds were recorded.
        static func recordUntilTheDiskFills(into url: URL, options: RecordingWriter.Options) async throws
            -> (RecordingWriter.Result, Double)
        {
            let writer = try RecordingWriter(url: url, options: options)
            let noise = try (0..<6).map { _ in try RecordingRecoveryTests.noise(width: 640, height: 360) }
            let start = 1_000.0
            try writer.begin(at: CMTime(hostSeconds: start))
            var host = start
            var frame = 0
            var nextAudio = start
            // Noise does not compress: the encoder writes about 1.7 MB a second, so the disk fills in
            // about 7 seconds of recording.
            while writer.failure == nil, host < start + 120 {
                writer.appendFrame(noise[frame % noise.count], at: CMTime(hostSeconds: host))
                while nextAudio <= host {
                    writer.appendAudio(
                        try RecordingFixtureTests.audioBuffer(at: nextAudio, frames: 1024, channels: 2),
                        to: .systemAudio)
                    nextAudio += 1024 / 48_000
                }
                frame += 1
                host = start + Double(frame) / 60
                try await Task.sleep(for: .microseconds(500))
            }
            let result = try await withCheckedThrowingContinuation { continuation in
                writer.finish(at: CMTime(hostSeconds: host)) { continuation.resume(with: $0) }
            }
            return (result, host - start)
        }
    }
}

/// A small disk image of its own, attached for one test so it can be filled up.
struct DiskImage {
    let image: URL
    let mountPoint: URL

    init(megabytes: Int) throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "LucidDisk-\(UUID().uuidString)")
        image = base.appendingPathExtension("dmg")
        mountPoint = base.appending(path: "volume", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        try Self.hdiutil(["create", "-size", "\(megabytes)m", "-fs", "HFS+", "-volname", "LucidTest", image.path])
        try Self.hdiutil(["attach", "-nobrowse", "-noautoopen", "-mountpoint", mountPoint.path, image.path])
    }

    var filler: URL { mountPoint.appending(path: "filler") }

    /// Takes all but `bytes` of the free space.
    func fill(leaving bytes: Int) throws {
        let free = try mountPoint.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
        try Data(count: max(0, free - bytes)).write(to: filler)
    }

    /// Gives back the space `fill` took.
    func emptyFiller() throws {
        try FileManager.default.removeItem(at: filler)
    }

    func detach() {
        try? Self.hdiutil(["detach", "-force", mountPoint.path])
        try? FileManager.default.removeItem(at: image)
        try? FileManager.default.removeItem(at: mountPoint.deletingLastPathComponent())
    }

    static func hdiutil(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "hdiutil \(arguments[0]) failed"])
        }
    }
}
