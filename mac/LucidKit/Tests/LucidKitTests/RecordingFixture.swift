import AVFoundation
import CoreMedia
import Foundation
import Testing

@testable import LucidKit

/// The fixture's recording and feeding helpers, kept apart from its tests.
extension RecordingFixtureTests {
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
        let cameraFeed =
            camera ? try cameraFeed(url: folder.appending(path: RecordingPackager.cameraFile), microphone: false) : nil
        var session = session
        session.camera = cameraFeed.map { .init(device: "Fixture Camera", options: $0.writer.options) }
        try session.start(in: folder)
        let results = try await feed([screen] + [cameraFeed].compactMap { $0 }, whileRecording: whileRecording)
        try beforePackaging(folder)
        let result = results[0]
        return try await RecordingPackager.save(
            .init(
                folder: folder, createdAt: session.createdAt, target: session.target, options: options, result: result,
                cursor: CursorEvents().track(
                    timeline: result.timeline, sources: result.sources, typingAvailable: false),
                camera: session.camera.map {
                    .init(device: $0.device, options: $0.options, result: .success(results[1]))
                },
                stoppedEarly: stoppedEarly))
    }

    static let cameraSize = CaptureSize(width: 192, height: 108)

    static func cameraFeed(url: URL, microphone: Bool) throws -> Feed {
        let options = RecordingWriter.Options(
            size: cameraSize, frameRate: 30, systemAudio: false, microphone: microphone)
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
            results.append(
                try await withCheckedThrowingContinuation { continuation in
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
            memset(
                base, Int32(value),
                CVPixelBufferGetBytesPerRowOfPlane(pixels, plane) * CVPixelBufferGetHeightOfPlane(pixels, plane))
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
        values.withUnsafeBytes {
            guard let base = $0.baseAddress else { return }
            _ = CMBlockBufferReplaceDataBytes(
                with: base, blockBuffer: data, offsetIntoDestination: 0, dataLength: bytes)
        }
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
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ])
        reader.add(output)
        reader.startReading()
        while let sample = output.copyNextSampleBuffer() {
            guard let pixels = sample.imageBuffer else { continue }
            CVPixelBufferLockBaseAddress(pixels, .readOnly)
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) else {
                CVPixelBufferUnlockBaseAddress(pixels, .readOnly)
                continue
            }
            let luma = base.assumingMemoryBound(to: UInt8.self)
            let centre = luma[
                CVPixelBufferGetBytesPerRowOfPlane(pixels, 0) * (CVPixelBufferGetHeight(pixels) / 2)
                    + CVPixelBufferGetWidth(pixels) / 2]
            CVPixelBufferUnlockBaseAddress(pixels, .readOnly)
            if centre > 128 { return sample.presentationTimeStamp.seconds }
        }
        return nil
    }

    static func firstLoudSample(in asset: AVURLAsset, track: AVAssetTrack) async throws -> Double? {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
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
