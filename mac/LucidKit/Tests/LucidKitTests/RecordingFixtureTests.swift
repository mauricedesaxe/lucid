import AVFoundation
import CoreMedia
import Foundation
import Testing

@testable import LucidKit

/// Makes a short recording through Lucid's real writer and packager, fed the way
/// ScreenCaptureKit feeds them: 60 fps 4:2:0 frames and 48 kHz audio stamped on the host clock.
/// One white frame and one click share a host time after a pause, so the files show whether
/// picture and sound stayed together. A camera file, fed 30 fps frames, sees the same flash.
///
/// Its tests, and the recovery tests nested in it, run one at a time: the fixture feeds samples
/// faster than real time, so another recording running at once takes the encoder and disk from it
/// and the writer drops frames.
@Suite(.serialized) struct RecordingFixtureTests {
    static let fps = 60
    static let frame = 1.0 / Double(fps)
    static let start = 1_000.0
    static let pauseAt = 1_001.0
    static let resumeAt = 1_001.5
    static let flashAt = 1_002.0
    static let stopAt = 1_003.0
    /// Recording time of the flash: host time less the start and the half-second pause.
    static let flashRecordingTime = flashAt - start - (resumeAt - pauseAt)

    @Test func audioAndVideoStayWithinOneFrameAndTheMP4StartsFast() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LucidFixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let manifest = try await Self.record(into: folder)
        let video = folder.appending(path: RecordingPackager.videoFile)
        let audio = folder.appending(path: RecordingPackager.audioFile)

        #expect(try MP4Boxes.isFastStart(video))
        #expect(try MP4Boxes.topLevel(of: video).prefix(2) == ["ftyp", "moov"])
        // Written as fragments while recording, saved as one ordinary movie.
        #expect(try !MP4Boxes.isFragmented(video))
        #expect(try MP4Boxes.isFastStart(audio))
        #expect(
            try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)) == [
                RecordingPackager.videoFile, RecordingPackager.audioFile, RecordingPackager.keyframesFile,
                RecordingPackager.cursorFile, RecordingManifest.fileName,
            ])
        #expect(manifest.frames?.dropped == 0)
        #expect(manifest.missing.isEmpty && manifest.stoppedEarly == nil)
        #expect(abs(manifest.duration - 2.5) < 0.001)
        #expect(manifest.audio?.tracks == [.systemAudio, .microphone])

        let asset = AVURLAsset(url: video)
        let duration = try await asset.load(.duration).seconds
        #expect(abs(duration - manifest.duration) < Self.frame)

        #expect(try await Self.framesAreStoredInDisplayOrder(in: asset))

        let flash = try #require(try await Self.firstBrightFrame(in: asset))
        print("flash frame at \(flash) s, expected \(Self.flashRecordingTime) s")
        #expect(abs(flash - Self.flashRecordingTime) < Self.frame)

        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(audioTracks.count == 2)
        for track in audioTracks {
            let click = try #require(try await Self.firstLoudSample(in: asset, track: track))
            print("MP4 audio track \(track.trackID) click at \(click) s, offset \(click - flash) s")
            #expect(abs(click - flash) < Self.frame)
        }
        let mixed = AVURLAsset(url: audio)
        let mixedTrack = try #require(try await mixed.loadTracks(withMediaType: .audio).first)
        let mixedClick = try #require(try await Self.firstLoudSample(in: mixed, track: mixedTrack))
        print("audio.m4a click at \(mixedClick) s, offset \(mixedClick - flash) s")
        #expect(abs(mixedClick - flash) < Self.frame)

        let keyframes = try #require(manifest.keyframes)
        let sheet = try #require(CGImageSourceCreateWithURL(folder.appending(path: keyframes.file) as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(sheet, 0, nil))
        #expect(image.width == keyframes.tileWidth * keyframes.columns)
        #expect(keyframes.times.count == 1)

        let saved = try RecordingManifest.decoder().decode(
            RecordingManifest.self, from: Data(contentsOf: folder.appending(path: RecordingManifest.fileName)))
        #expect(saved == manifest)
    }

    /// When capture fails partway and a file cannot be made, what was recorded still lands in
    /// the library with recording.json naming what is missing.
    @Test func aRecordingMissingAFileIsStillListedInTheLibrary() async throws {
        let library = FileManager.default.temporaryDirectory.appending(path: "LucidLibrary-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: library) }
        let folder = try RecordingLibrary(root: library).newRecordingFolder(at: Date())
        let manifest = try await Self.record(into: folder, stoppedEarly: "That display is no longer connected.") {
            folder in
            // A folder where keyframes.webp belongs makes writing it fail.
            try FileManager.default.createDirectory(
                at: folder.appending(path: "\(RecordingPackager.keyframesFile)/blocked"),
                withIntermediateDirectories: true)
        }
        #expect(manifest.keyframes == nil)
        #expect(manifest.missing.count == 1)
        #expect(manifest.missing.first?.hasPrefix("\(RecordingPackager.keyframesFile): ") == true)
        #expect(manifest.audio != nil && manifest.cursor == RecordingPackager.cursorFile && manifest.video.fastStart)
        #expect(manifest.stoppedEarly == "That display is no longer connected.")
        #expect(
            RecordingLibrary(root: library).recordings().map(\.folder.lastPathComponent) == [folder.lastPathComponent])
    }

    /// The camera beside the screen keeps the screen recording's clock: a flash seen by both at
    /// one host moment, after a pause, lands at the same time in recording.mp4 and camera.mp4,
    /// and the microphone's click with it.
    @Test func theCameraBesideTheScreenStaysWithinOneFrameOfIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LucidCameraFixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let manifest = try await Self.record(into: folder, camera: true)
        let cameraURL = folder.appending(path: RecordingPackager.cameraFile)
        let camera = try #require(manifest.camera)
        #expect(camera.file == RecordingPackager.cameraFile && camera.fastStart && camera.frameRate == 30)
        #expect(camera.width == Self.cameraSize.width && camera.height == Self.cameraSize.height)
        #expect(camera.frames?.dropped == 0)
        #expect(try MP4Boxes.isFastStart(cameraURL) && !MP4Boxes.isFragmented(cameraURL))
        #expect(manifest.missing.isEmpty)

        let screenAsset = AVURLAsset(url: folder.appending(path: RecordingPackager.videoFile))
        let cameraAsset = AVURLAsset(url: cameraURL)
        #expect(try await cameraAsset.loadTracks(withMediaType: .audio).isEmpty)
        let cameraDuration = try await cameraAsset.load(.duration).seconds
        print("camera.mp4 lasts \(cameraDuration) s, recording.json says \(manifest.duration) s")
        #expect(abs(cameraDuration - manifest.duration) < 1.0 / 30)

        let screenFlash = try #require(try await Self.firstBrightFrame(in: screenAsset))
        let cameraFlash = try #require(try await Self.firstBrightFrame(in: cameraAsset))
        let microphone = try #require(try await screenAsset.loadTracks(withMediaType: .audio).last)
        let click = try #require(try await Self.firstLoudSample(in: screenAsset, track: microphone))
        print("screen flash \(screenFlash) s, camera flash \(cameraFlash) s, microphone click \(click) s")
        #expect(abs(cameraFlash - Self.flashRecordingTime) < Self.frame)
        #expect(abs(cameraFlash - screenFlash) < Self.frame)
        #expect(abs(click - cameraFlash) < Self.frame)
    }

    /// A camera-only recording saves the same files as a screen recording, less the pointer
    /// track: the camera with the microphone in recording.mp4, audio.m4a, keyframes and
    /// recording.json, with sound and picture together.
    @Test func aCameraOnlyRecordingSavesTheCameraWithTheMicrophone() async throws {
        let library = FileManager.default.temporaryDirectory.appending(path: "LucidCameraOnly-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: library) }
        let folder = try RecordingLibrary(root: library).newRecordingFolder(at: Date())
        let feed = try Self.cameraFeed(url: folder.appending(path: RecordingPackager.videoFile), microphone: true)
        let result = try await Self.feed([feed])[0]
        let manifest = try await RecordingPackager.package(
            .init(
                folder: folder, createdAt: Date(timeIntervalSince1970: 1_798_761_600),
                target: .init(kind: .camera, name: "Fixture Camera"), options: feed.writer.options, result: result,
                cursor: nil))

        #expect(manifest.target.kind == .camera && manifest.camera == nil && manifest.cursor == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: RecordingPackager.cursorFile).path))
        #expect(manifest.video.fastStart && manifest.video.frameRate == 30 && manifest.missing.isEmpty)
        #expect(manifest.audio?.tracks == [.microphone] && manifest.keyframes != nil)
        let asset = AVURLAsset(url: folder.appending(path: RecordingPackager.videoFile))
        let flash = try #require(try await Self.firstBrightFrame(in: asset))
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let click = try #require(try await Self.firstLoudSample(in: asset, track: track))
        print("camera-only flash \(flash) s, microphone click \(click) s")
        #expect(abs(flash - Self.flashRecordingTime) < Self.frame && abs(click - flash) < Self.frame)
        #expect(RecordingLibrary(root: library).recordings().first?.manifest == manifest)
    }
}
