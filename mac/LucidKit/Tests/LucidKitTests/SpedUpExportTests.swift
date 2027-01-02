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

    /// A section sped up 1.5 times from 4.2 to 9 s ends on a recorded frame, and the reader hands that frame out a
    /// microsecond before the section's end without an IOSurface. The writer could not encode it, failed, and refused
    /// the next sound sample, so the export stopped with "a sound sample was refused".
    @Test func aSpedUpSectionEndingOnARecordedFrameExportsWithItsSound() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LucidSpedUp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await Self.writeClip(to: folder.appending(path: RecordingPackager.videoFile))
        let edit = StudioEdit(speeds: [SpeedSpan(span: TimeSpan(start: 4.2, end: 9), rate: 1.5)])
        var project = StudioProject(video: RecordingPackager.videoFile)
        project.commit(edit, change: "Speed up")
        try project.write(in: folder)
        let length = StudioTimeMap(edit: edit, duration: Self.seconds).outputDuration

        let asset = AVURLAsset(url: try await RecordingExporter.export(folder: folder))
        #expect(abs(try await asset.load(.duration).seconds - length) < 0.05)
        let sound = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        #expect(abs(try await sound.load(.timeRange).end.seconds - length) < 0.05)
    }
}
