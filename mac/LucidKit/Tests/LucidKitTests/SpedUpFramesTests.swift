import AVFoundation
import CoreVideo
import Foundation
import Testing

@testable import LucidKit

/// A sped-up section exported as the studio does: every frame on the export's fixed grid, each masked when a mask
/// shows at any moment it is on screen for.
struct SpedUpFramesTests {

    static let size = CaptureSize(width: 320, height: 180)
    /// The mask, over the plain right half of the clip.
    static let maskRect = NormalizedRect(x: 0.6, y: 0.2, width: 0.3, height: 0.6)

    /// A 4 s clip at 60 frames a second whose left half shows each frame's number in 8 bars, sped up 4x from 1 s to
    /// 2.5 s and from 3.5 s to the end. The output is 0–1 s at normal speed, 1–1.375 s fast, 1.375–2.375 s at normal
    /// speed and 2.375–2.5 s fast. One mask, from 1.6 s to 2.24 s, shows from 1.15 s to 1.31 s and ends partway
    /// through a frame of the export's 60 fps grid, which still carries it; the other, from 3.7 s to 3.99 s, shows
    /// from 2.425 s to 2.4975 s and ends during the last frame.
    @Test func theExportKeepsSixtyFramesASecondWhereTheRecordingIsSpedUp() async throws {
        let folder = try Self.clipFolder(frames: 240)
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try await RecordingPackager.package(
            .init(
                folder: folder, createdAt: Date(timeIntervalSince1970: 1_798_845_073),
                target: .init(kind: .display, name: "Numbered clip"),
                options: .init(size: Self.size, frameRate: 60, systemAudio: false, microphone: false),
                stoppedEarly: nil))
        let masks = [(1.6, 2.24), (3.7, 3.99)].map {
            TimedMark(
                mark: StillMark(shape: .mask(Self.maskRect, .solid), color: RGBA(hex: 0x1C1C1E)), start: $0, end: $1)
        }
        try RecordingAnnotations(
            video: AnnotatedVideo(name: RecordingPackager.videoFile, width: Self.size.width, height: Self.size.height),
            marks: masks
        ).write(in: folder)
        let edit = StudioEdit(speeds: [
            SpeedSpan(span: TimeSpan(start: 1, end: 2.5), rate: 4),
            SpeedSpan(span: TimeSpan(start: 3.5, end: 4), rate: 4),
        ])
        var project = StudioProject(video: RecordingPackager.videoFile)
        project.commit(edit, change: "Sped up")
        try project.write(in: folder)

        let frames = try await RedactionCoverageTests.frames(of: try await RecordingExporter.export(folder: folder))
        let map = StudioTimeMap(edit: edit, duration: 4)
        let times = frames.map(\.time)
        let count = { (from: Double, to: Double) in times.filter { $0 >= from - 1e-3 && $0 < to - 1e-3 }.count }
        #expect(count(0, 1) == 60, "every frame before the first fast part")
        #expect(count(1.375, 2.375) == 60, "every frame between the fast parts")
        // The grid's 23 frames that start from 1 s to 1.375 s.
        #expect(count(1, 1.375) == 23, "\(count(1, 1.375)) frames in the first fast part, not 90")
        // The grid's 7 frames that start from 2.375 s, partway through a frame, to the end at 2.5 s.
        #expect(count(2.375, 3) == 7, "\(count(2.375, 3)) frames in the last fast part, not 30")
        let shownSpans = masks.map { map.outputSpans(from: $0.start, to: $0.end ?? 4) }
        for (index, frame) in frames.enumerated() {
            let until = index + 1 < frames.count ? frames[index + 1].time : map.outputDuration
            let number = Self.number(in: frame.pixels)
            let shown = try #require(map.output(at: Double(number) / 60), "frame \(number) is not in the edit")
            // The picture is the newest one the recording had by then, or one from less than a frame of the grid before it.
            #expect(
                shown <= frame.time + 1e-3 && frame.time - shown < 1.0 / 60 + 1e-3,
                "frame at \(frame.time) s shows recording frame \(number), from \(shown) s")
            let masked = RedactionCoverageTests.uncoveredPixels(Self.maskRect, in: frame.pixels) == 0
            // A frame is masked when a mask shows at any moment of its time on screen. The export's clock ticks 600
            // times a second and may move a cut by half a tick, so a frame within a tick of a mask's edge is left to
            // the check below.
            let tick = 1.0 / 600
            let spans = shownSpans.joined()
            if !spans.contains(where: {
                abs(frame.time - $0.end) < tick || abs(until - $0.start) < tick
            }) {
                #expect(masked == spans.contains { $0.start < until && frame.time < $0.end }, "mask at \(frame.time) s")
            }
            // A picture from while a mask covered it shows unmasked no longer than the recording held it.
            if masks.contains(where: { $0.start <= Double(number) / 60 && Double(number) / 60 < $0.end ?? 4 }),
                !masked
            {
                let next = map.output(at: Double(number + 1) / 60) ?? map.outputDuration
                #expect(until <= next + 1e-3, "frame \(number), masked when recorded, shows unmasked until \(until) s")
            }
        }
    }

    /// The frame number the 8 bars on the left half show, the first bar the highest bit.
    static func number(in pixels: PixelBuffer) -> Int {
        (0..<8).reduce(0) { value, bar in
            let pixel = pixels.pixel(x: bar * 20 + 10, y: 90)
            return value * 2 + (pixel.r > 128 ? 1 : 0)
        }
    }

    /// A folder holding recording.mp4: `frames` frames at 60 a second, each showing its number.
    static func clipFolder(frames: Int) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LucidSpedUp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let writer = try AVAssetWriter(outputURL: folder.appending(path: RecordingPackager.videoFile), fileType: .mp4)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
            ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for number in 0..<frames {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.001) }
            let time = CMTime(value: CMTimeValue(number), timescale: 60)
            #expect(adaptor.append(try Self.numberedFrame(number), withPresentationTime: time))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: 60))
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        #expect(writer.status == .completed)
        return folder
    }

    /// A frame whose left half shows `number` in 8 black or white bars and whose right half is white.
    static func numberedFrame(_ number: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, size.width, size.height, kCVPixelFormatType_32BGRA, nil, &buffer)
        let pixels = try #require(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(pixels)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let bar = x / 20
                let white = bar >= 8 || (number >> (7 - bar)) & 1 == 1
                let offset = y * row + x * 4
                for channel in 0..<3 { base[offset + channel] = white ? 255 : 0 }
                base[offset + 3] = 255
            }
        }
        return pixels
    }
}
