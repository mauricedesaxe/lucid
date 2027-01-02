import AVFoundation
import Foundation
import Testing

@testable import LucidKit

/// Sped-up sections export with their sound, on a clip shaped like a window recording: 60 fps with AAC 48 kHz
/// stereo sound.
@Suite(.serialized, .timeLimit(.minutes(1))) struct SpedUpExportTests {
    static let seconds = 17.8
    static let size = (width: 320, height: 180)

    /// The clip `seconds` long, every frame a new grey and the sound a steady tone.
    static func writeClip(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let video = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
            ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: video,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height,
            ])
        let sound = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2])
        writer.add(video)
        writer.add(sound)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let frames = Int(seconds * 60), samples = Int(seconds * 48_000)
        var frame = 0, sample = 0
        while frame < frames || sample < samples {
            // The writer takes each input only while it is not too far ahead of the other.
            let videoReady = frame < frames && video.isReadyForMoreMediaData
            let soundReady = sample < samples && sound.isReadyForMoreMediaData
            if videoReady && (!soundReady || Double(frame) / 60 <= Double(sample) / 48_000) {
                let pool = try #require(adaptor.pixelBufferPool)
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
                let pixels = try #require(buffer)
                CVPixelBufferLockBaseAddress(pixels, [])
                memset(CVPixelBufferGetBaseAddress(pixels), Int32(frame % 256), CVPixelBufferGetDataSize(pixels))
                CVPixelBufferUnlockBaseAddress(pixels, [])
                #expect(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 60)))
                frame += 1
                if frame == frames { video.markAsFinished() }
            } else if soundReady {
                let count = min(1024, samples - sample)
                #expect(sound.append(try tone(from: sample, count: count)))
                sample += count
                if sample == samples { sound.markAsFinished() }
            } else {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            writer.finishWriting { done.resume() }
        }
        #expect(writer.status == .completed)
    }

    /// `count` stereo float samples of a 440 Hz tone from sample `start` at 48 kHz.
    static func tone(from start: Int, count: Int) throws -> CMSampleBuffer {
        var description = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1,
            mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &format)
        let values = (0..<count).flatMap { index in
            let value = Float(sin(2 * Double.pi * 440 * Double(start + index) / 48_000) * 0.3)
            return [value, value]
        }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: count * 8, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: count * 8, flags: 0, blockBufferOut: &block)
        let data = try #require(block)
        let copied = values.withUnsafeBytes { bytes in
            bytes.baseAddress.map {
                CMBlockBufferReplaceDataBytes(
                    with: $0, blockBuffer: data, offsetIntoDestination: 0, dataLength: count * 8)
            }
        }
        #expect(copied == kCMBlockBufferNoErr)
        var buffer: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: data, formatDescription: try #require(format), sampleCount: count,
            presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: 48_000), packetDescriptions: nil,
            sampleBufferOut: &buffer)
        return try #require(buffer)
    }

    /// A folder holding the clip with a section sped up 1.5 times from 4.2 to 9 s, and the export's length.
    static func spedUpFolder() async throws -> (URL, Double) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LucidSpedUp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await writeClip(to: folder.appending(path: RecordingPackager.videoFile))
        let edit = StudioEdit(speeds: [SpeedSpan(span: TimeSpan(start: 4.2, end: 9), rate: 1.5)])
        var project = StudioProject(video: RecordingPackager.videoFile)
        project.commit(edit, change: "Speed up")
        try project.write(in: folder)
        return (folder, StudioTimeMap(edit: edit, duration: seconds).outputDuration)
    }

    /// Sound reads that never return for the first `stalls` readers, as AVFoundation's sped-up sound reader
    /// sometimes does under load; `release()` lets the held reads return.
    final class StallingSound: @unchecked Sendable {
        private let lock = NSLock()
        private var readers: [ObjectIdentifier] = []
        private var holding = false
        private let held = DispatchSemaphore(value: 0)
        let stalls: Int

        init(stalls: Int) { self.stalls = stalls }

        func read(_ output: AVAssetReaderOutput) -> CMSampleBuffer? {
            let index = lock.withLock {
                let id = ObjectIdentifier(output)
                if !readers.contains(id) { readers.append(id) }
                return readers.firstIndex(of: id) ?? 0
            }
            guard index < stalls else { return output.copyNextSampleBuffer() }
            lock.withLock { holding = true }
            held.wait()
            held.signal()
            return nil
        }

        func release() { held.signal() }

        /// Whether a read is held now.
        var isHolding: Bool { lock.withLock { holding } }
    }

    /// An export whose sound read never returns stopped nowhere and the studio waited for it forever; it now ends
    /// as stalled after a second try, and leaves no export behind.
    @Test func anExportWhoseSoundNeverComesEndsAsStalled() async throws {
        let (folder, _) = try await Self.spedUpFolder()
        let sound = StallingSound(stalls: 2)
        defer {
            sound.release()
            try? FileManager.default.removeItem(at: folder)
        }
        await #expect(throws: RecordingExporter.Failure.stalled) {
            try await RecordingExporter.export(
                folder: folder, progress: { _ in }, stallLimit: .seconds(2), readSound: sound.read)
        }
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(!left.contains(RecordingExporter.exportFolder) && !left.contains(RecordingExporter.partialFolder))
    }

    /// Cancelling an export while its sound read is stuck ends it within seconds and leaves no export behind; it
    /// waited on the stuck read forever. The held read is let go after 8 s, so a broken export fails the check on
    /// time instead of hanging the suite.
    @Test func cancellingWhileTheSoundIsStuckEndsTheExport() async throws {
        let (folder, _) = try await Self.spedUpFolder()
        let sound = StallingSound(stalls: 1)
        defer {
            sound.release()
            try? FileManager.default.removeItem(at: folder)
        }
        let export = Task {
            try await RecordingExporter.export(
                folder: folder, progress: { _ in }, stallLimit: .seconds(50), readSound: sound.read)
        }
        while !sound.isHolding { try await Task.sleep(for: .milliseconds(20)) }
        let letGo = Task {
            try await Task.sleep(for: .seconds(8))
            sound.release()
        }
        let cancelled = ContinuousClock.now
        export.cancel()
        await #expect(throws: CancellationError.self) { try await export.value }
        #expect(ContinuousClock.now - cancelled < .seconds(3))
        letGo.cancel()
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(!left.contains(RecordingExporter.exportFolder) && !left.contains(RecordingExporter.partialFolder))
    }

    /// An export whose first try stalls finishes on its second, with its sound. Its limit leaves the healthy
    /// second try room on a busy Mac.
    @Test func anExportThatStallsOnceFinishesOnItsSecondTry() async throws {
        let (folder, length) = try await Self.spedUpFolder()
        let sound = StallingSound(stalls: 1)
        defer {
            sound.release()
            try? FileManager.default.removeItem(at: folder)
        }
        let url = try await RecordingExporter.export(
            folder: folder, progress: { _ in }, stallLimit: .seconds(10), readSound: sound.read)
        let track = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).first)
        #expect(abs(try await track.load(.timeRange).end.seconds - length) < 0.05)
    }

    /// A section sped up 1.5 times from 4.2 to 9 s ends on a recorded frame, and the reader hands that frame out a
    /// microsecond before the section's end without an IOSurface. The writer could not encode it, failed, and refused
    /// the next sound sample, so the export stopped with "a sound sample was refused".
    @Test func aSpedUpSectionEndingOnARecordedFrameExportsWithItsSound() async throws {
        let (folder, length) = try await Self.spedUpFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let asset = AVURLAsset(url: try await RecordingExporter.export(folder: folder))
        #expect(abs(try await asset.load(.duration).seconds - length) < 0.05)
        let sound = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        #expect(abs(try await sound.load(.timeRange).end.seconds - length) < 0.05)
    }

    /// A pointer moving through a section sped up twice from 4 to 12 s exports with no two frames at one time: every
    /// frame sits on the export's fixed grid of one frame per 1/rate s. Two frames at one time made the writer fail
    /// now and then with -16364, reported as "a sound sample was refused" or "a frame was refused".
    @Test func aPointerMovingThroughASpedUpSectionWritesEachFrameOnItsOwnTick() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LucidSpedUp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await Self.writeClip(to: folder.appending(path: RecordingPackager.videoFile))
        let moves = stride(from: 0.0, to: Self.seconds, by: 0.01).map { t in
            CursorTrack.PointerSample(t: t, x: 20 + 280 * abs(sin(t)), y: 90)
        }
        let picture = CursorTrack.SourceFrame(t: 0, x: 0, y: 0, width: 320, height: 180)
        let cursor = CursorTrack(sources: [picture], moves: moves, clicks: [], typing: [], typingAvailable: false)
        try JSONEncoder().encode(cursor).write(to: folder.appending(path: RecordingPackager.cursorFile))
        var project = StudioProject(video: RecordingPackager.videoFile)
        project.commit(StudioEdit(speeds: [SpeedSpan(span: TimeSpan(start: 4, end: 12), rate: 2)]), change: "Speed up")
        try project.write(in: folder)

        let asset = AVURLAsset(url: try await RecordingExporter.export(folder: folder))
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: try #require(try await asset.loadTracks(withMediaType: .video).first), outputSettings: nil)
        reader.add(output)
        #expect(reader.startReading())
        var times: [CMTime] = []
        while let sample = output.copyNextSampleBuffer() {
            if sample.numSamples > 0 { times.append(sample.presentationTimeStamp) }
        }
        let shared = Dictionary(grouping: times, by: { $0 }).filter { $0.value.count > 1 }.keys.map(\.seconds).sorted()
        #expect(shared.isEmpty, "frames sharing a time: \(shared)")
    }
}
