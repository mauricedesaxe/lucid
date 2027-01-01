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
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)) == [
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
        let manifest = try await Self.record(into: folder, stoppedEarly: "That display is no longer connected.") { folder in
            // A folder where keyframes.webp belongs makes writing it fail.
            try FileManager.default.createDirectory(
                at: folder.appending(path: "\(RecordingPackager.keyframesFile)/blocked"), withIntermediateDirectories: true)
        }
        #expect(manifest.keyframes == nil)
        #expect(manifest.missing.count == 1)
        #expect(manifest.missing.first?.hasPrefix("\(RecordingPackager.keyframesFile): ") == true)
        #expect(manifest.audio != nil && manifest.cursor == RecordingPackager.cursorFile && manifest.video.fastStart)
        #expect(manifest.stoppedEarly == "That display is no longer connected.")
        #expect(RecordingLibrary(root: library).recordings().map(\.folder.lastPathComponent) == [folder.lastPathComponent])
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
        let manifest = try await RecordingPackager.package(.init(
            folder: folder, createdAt: Date(timeIntervalSince1970: 1_798_761_600),
            target: .init(kind: .camera, name: "Fixture Camera"), options: feed.writer.options, result: result, cursor: nil))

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

    // MARK: - Making the fixture

    /// One file the fixture writes, fed like its live source: the screen at 60 fps, a camera at 30.
    struct Feed {
        var writer: RecordingWriter
        var fps: Int
        var size: CaptureSize
    }

    static let options = RecordingWriter.Options(
        size: CaptureSize(width: 320, height: 180), frameRate: fps, systemAudio: true, microphone: true)
    static let session = RecordingSession(
        createdAt: Date(timeIntervalSince1970: 1_798_761_600), target: .init(kind: .display, name: "Fixture"),
        options: options)

    /// Records the fixture into `folder`, with the camera beside the screen when `camera`, and
    /// saves it the way the app does. `whileRecording` sees each sample's host time once it has
    /// been handed to the writers.
    static func record(
        into folder: URL, stoppedEarly: String? = nil, camera: Bool = false,
        beforePackaging: (URL) throws -> Void = { _ in }, whileRecording: (Double) async throws -> Void = { _ in }
    ) async throws -> RecordingManifest {
        let screen = Feed(
            writer: try RecordingWriter(url: folder.appending(path: RecordingPackager.videoFile), options: options),
            fps: fps, size: options.size)
        let cameraFeed = camera ? try cameraFeed(url: folder.appending(path: RecordingPackager.cameraFile), microphone: false) : nil
        var session = session
        session.camera = cameraFeed.map { .init(device: "Fixture Camera", options: $0.writer.options) }
        try session.start(in: folder)
        let results = try await feed([screen] + [cameraFeed].compactMap { $0 }, whileRecording: whileRecording)
        try beforePackaging(folder)
        let result = results[0]
        return try await RecordingPackager.save(.init(
            folder: folder, createdAt: session.createdAt, target: session.target, options: options, result: result,
            cursor: CursorEvents().track(timeline: result.timeline, sources: result.sources, typingAvailable: false),
            camera: session.camera.map { .init(device: $0.device, options: $0.options, result: .success(results[1])) },
            stoppedEarly: stoppedEarly))
    }

    static let cameraSize = CaptureSize(width: 192, height: 108)

    static func cameraFeed(url: URL, microphone: Bool) throws -> Feed {
        let options = RecordingWriter.Options(size: cameraSize, frameRate: 30, systemAudio: false, microphone: microphone)
        return Feed(writer: try RecordingWriter(url: url, options: options), fps: 30, size: cameraSize)
    }

    /// Feeds every file's frames, and system and microphone audio to the files that take them, in
    /// host-time order through one RecordingClock, then finishes each file at the stop.
    /// `whileRecording` sees each sample's host time once it has been handed to the writers.
    static func feed(
        _ feeds: [Feed], whileRecording: (Double) async throws -> Void = { _ in }
    ) async throws -> [RecordingWriter.Result] {
        // Samples in host-time order, as each capture queue delivers them.
        enum Sample { case frame(Int, Double), system(Double), microphone(Double) }
        var samples: [(Double, Sample)] = []
        for (index, feed) in feeds.enumerated() {
            let interval = 1 / Double(feed.fps)
            var t = start - 0.1
            while t < stopAt + 0.05 { samples.append((t, .frame(index, t))); t += interval }
        }
        var t = start - 0.05
        while t < stopAt + 0.05 { samples.append((t, .system(t))); t += 1024 / 48_000 }
        t = start - 0.013
        while t < stopAt + 0.05 { samples.append((t, .microphone(t))); t += 480 / 48_000 }
        samples.sort { $0.0 < $1.0 }

        let clock = RecordingClock(tracks: feeds.map(\.writer))
        var begun = false, paused = false, resumed = false
        for (time, sample) in samples {
            if !begun, time >= start { try clock.begin(at: CMTime(hostSeconds: start)); begun = true }
            if !paused, time >= pauseAt { clock.pause(at: CMTime(hostSeconds: pauseAt)); paused = true }
            if !resumed, time >= resumeAt { clock.resume(at: CMTime(hostSeconds: resumeAt)); resumed = true }
            switch sample {
            case .frame(let index, let host):
                let feed = feeds[index]
                let bright = abs(host - flashAt) < 0.5 / Double(feed.fps)
                feed.writer.appendFrame(try pixelBuffer(bright: bright, size: feed.size), at: CMTime(hostSeconds: host))
            case .system(let host):
                for feed in feeds where feed.writer.options.systemAudio {
                    feed.writer.appendAudio(try audioBuffer(at: host, frames: 1024, channels: 2), to: .systemAudio)
                }
            case .microphone(let host):
                for feed in feeds where feed.writer.options.microphone {
                    feed.writer.appendAudio(try audioBuffer(at: host, frames: 480, channels: 1), to: .microphone)
                }
            }
            // A real-time input needs a moment between samples, as a live capture gives it.
            try await Task.sleep(for: .microseconds(200))
            try await whileRecording(time)
        }
        var results: [RecordingWriter.Result] = []
        for feed in feeds {
            results.append(try await withCheckedThrowingContinuation { continuation in
                feed.writer.finish(at: CMTime(hostSeconds: stopAt)) { continuation.resume(with: $0) }
            })
        }
        return results
    }

    static func pixelBuffer(bright: Bool, size: CaptureSize) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(
            nil, size.width, size.height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let pixels = try #require(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        for (plane, value) in [(0, UInt8(bright ? 235 : 32)), (1, UInt8(128))] {
            let base = CVPixelBufferGetBaseAddressOfPlane(pixels, plane)
            memset(base, Int32(value), CVPixelBufferGetBytesPerRowOfPlane(pixels, plane) * CVPixelBufferGetHeightOfPlane(pixels, plane))
        }
        return pixels
    }

    /// Float 48 kHz audio that is silent except for a full-scale click starting exactly at the flash.
    static func audioBuffer(at host: Double, frames: Int, channels: Int) throws -> CMSampleBuffer {
        var values = [Float](repeating: 0, count: frames * channels)
        for index in 0..<frames {
            let time = host + Double(index) / 48_000
            if time >= flashAt - 0.5 / 48_000, time < flashAt + 0.005 {
                for channel in 0..<channels { values[index * channels + channel] = 0.9 }
            }
        }
        var format = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * channels),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        var description: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &format, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &description)
        let bytes = values.count * 4
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        let data = try #require(block)
        values.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: data, offsetIntoDestination: 0, dataLength: bytes) }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: data, formatDescription: try #require(description), sampleCount: frames,
            presentationTimeStamp: CMTime(hostSeconds: host), packetDescriptions: nil, sampleBufferOut: &sample)
        return try #require(sample)
    }

    // MARK: - Measuring the files

    /// Whether each stored frame is shown after the one stored before it, as with no reordering.
    static func framesAreStoredInDisplayOrder(in asset: AVURLAsset) async throws -> Bool {
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        reader.startReading()
        var last = CMTime.negativeInfinity
        while let sample = output.copyNextSampleBuffer() {
            guard sample.numSamples > 0 else { continue }
            guard sample.presentationTimeStamp > last else { return false }
            last = sample.presentationTimeStamp
        }
        return reader.status == .completed
    }

    static func firstBrightFrame(in asset: AVURLAsset) async throws -> Double? {
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        reader.add(output)
        reader.startReading()
        while let sample = output.copyNextSampleBuffer() {
            guard let pixels = sample.imageBuffer else { continue }
            CVPixelBufferLockBaseAddress(pixels, .readOnly)
            let luma = CVPixelBufferGetBaseAddressOfPlane(pixels, 0)!.assumingMemoryBound(to: UInt8.self)
            let centre = luma[CVPixelBufferGetBytesPerRowOfPlane(pixels, 0) * (CVPixelBufferGetHeight(pixels) / 2)
                + CVPixelBufferGetWidth(pixels) / 2]
            CVPixelBufferUnlockBaseAddress(pixels, .readOnly)
            if centre > 128 { return sample.presentationTimeStamp.seconds }
        }
        return nil
    }

    static func firstLoudSample(in asset: AVURLAsset, track: AVAssetTrack) async throws -> Double? {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(output)
        reader.startReading()
        while let sample = output.copyNextSampleBuffer() {
            let channels = Int(sample.formatDescription?.audioStreamBasicDescription?.mChannelsPerFrame ?? 1)
            let rate = sample.formatDescription?.audioStreamBasicDescription?.mSampleRate ?? 48_000
            guard let block = sample.dataBuffer else { continue }
            let data = try block.dataBytes()
            let values = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            if let index = values.firstIndex(where: { abs($0) > 0.5 }) {
                return sample.presentationTimeStamp.seconds + Double(index / channels) / rate
            }
        }
        return nil
    }
}
