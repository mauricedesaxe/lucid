import AVFoundation
import CoreVideo
import Foundation
import Testing

@testable import LucidKit

/// Rule: every frame of an exported video that is on screen at any moment inside a redaction's time range has
/// that redaction's whole rectangle covered.
///
/// Bounded check on the real exporter: a white clip whose frames last unequal times, as a screen recording's do,
/// is exported once for every redaction time range whose ends are any frame's start, any point between two
/// frames, the clip's end or (for the end) the end of the recording. Every frame of every export is decoded and
/// every pixel each rectangle touches is read.
@Suite(.serialized) struct RedactionCoverageTests {
    /// When each frame starts, in seconds; the clip lasts until `clipEnd`.
    static let frameTimes = [0.0, 1.0 / 30, 0.1, 0.25, 0.3, 0.55]
    static let clipEnd = 0.7
    static let size = CaptureSize(width: 320, height: 180)
    /// A rectangle off the pixel grid, one on the right edge and one narrower than a pixel.
    static let rects = [
        NormalizedRect(x: 0.131, y: 0.27, width: 0.413, height: 0.331),
        NormalizedRect(x: 0.9, y: 0.0, width: 0.1, height: 0.2),
        NormalizedRect(x: 0.5017, y: 0.7, width: 0.0021, height: 0.1),
    ]

    /// Every start and end a redaction is checked with: frame starts, points between frames and the clip's end.
    static var boundaries: [Double] {
        let mids = zip(frameTimes, frameTimes.dropFirst() + [clipEnd]).map { ($0 + $1) / 2 }
        return (frameTimes + mids + [clipEnd]).sorted()
    }

    /// Every (start, end) pair, end after start, plus every start running to the end of the recording.
    static var ranges: [(Double, Double?)] {
        let values = boundaries
        var all: [(Double, Double?)] = []
        for (i, start) in values.enumerated() {
            for end in values[(i + 1)...] { all.append((start, end)) }
            all.append((start, nil))
        }
        return all
    }

    @Test func everyFrameInsideARedactionHasItsRectangleCovered() async throws {
        let folder = try Self.clipFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var checkedFrames = 0
        for (start, end) in Self.ranges {
            let marks = Self.rects.map { rect in
                TimedMark(
                    mark: StillMark(shape: .mask(rect, .solid), color: RGBA(hex: 0x1C1C1E)), start: start, end: end)
            }
            try RecordingAnnotations(
                video: AnnotatedVideo(
                    name: RecordingPackager.videoFile, width: Self.size.width, height: Self.size.height), marks: marks
            )
            .write(in: folder)
            let export = try await RecordingExporter.export(folder: folder)
            let frames = try await Self.frames(of: export)
            // The frames sit on the grid of the frame rate export.json names, from the start to the clip's end.
            let rate = try ExportManifest.read(in: folder.appending(path: RecordingExporter.exportFolder)).video
                .frameRate
            let step = 1 / Double(rate)
            for (index, frame) in frames.enumerated() {
                #expect(
                    abs(frame.time - Double(index) * step) < 0.002, "frame \(index) at \(frame.time) s is off its grid")
            }
            #expect(
                abs(Double(frames.count) * step - Self.clipEnd) < step,
                "\(frames.count) frames of \(step) s for the clip")
            for (index, frame) in frames.enumerated() {
                let until = index + 1 < frames.count ? frames[index + 1].time : Self.clipEnd
                let shown = start < until && (end ?? .infinity) > frame.time
                for rect in Self.rects {
                    let uncovered = Self.uncoveredPixels(rect, in: frame.pixels)
                    if shown {
                        #expect(
                            uncovered == 0,
                            "frame at \(frame.time) s, redaction \(start)–\(String(describing: end)), \(rect): \(uncovered) pixels uncovered"
                        )
                    }
                }
                if !shown {
                    // Outside every range the picture is untouched, so the check is not passing a dark export.
                    #expect(
                        Self.uncoveredPixels(Self.rects[0], in: frame.pixels) > 0,
                        "frame at \(frame.time) s is covered outside \(start)–\(String(describing: end))")
                }
                checkedFrames += 1
            }
        }
        print("checked \(Self.ranges.count) redaction ranges, \(checkedFrames) exported frames")
    }

    /// A mark drawn while recording shows in the export only on frames on screen during it, at its place, even when
    /// it starts and ends while the recording holds one picture and between two ticks of the video's clock, and the
    /// original recording stays as it was.
    @Test func inkShowsOnlyDuringItsTimeAndTheOriginalIsUntouched() async throws {
        let folder = try Self.clipFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = try Data(contentsOf: folder.appending(path: RecordingPackager.videoFile))
        let box = StillMark(
            shape: .box(NormalizedRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)), color: RGBA(hex: 0xFF3B30),
            lineWidth: 0.05)
        try RecordingAnnotations(
            video: AnnotatedVideo(name: RecordingPackager.videoFile, width: Self.size.width, height: Self.size.height),
            marks: [
                TimedMark(
                    mark: box, start: 0.27537, end: 0.42563,
                    source: SourceRect(CGRect(x: 0, y: 0, width: 320, height: 180)))
            ]
        ).write(in: folder)
        let frames = try await Self.frames(of: try await RecordingExporter.export(folder: folder))
        // On the box's left edge, 9 pixels wide from x 64, halfway down.
        let x = 68, y = 90
        // A frame carries the box when it is on screen for more than one tick (1/600 s) of the box's time.
        let tick = 1.0 / 600
        var drawn = 0
        for (index, frame) in frames.enumerated() {
            let until = index + 1 < frames.count ? frames[index + 1].time : Self.clipEnd
            let pixel = frame.pixels.pixel(x: x, y: y)
            let red = pixel.r > 180 && pixel.g < 120
            #expect(
                red == (until > 0.27537 + tick && frame.time < 0.42563 - tick), "frame at \(frame.time) s: \(pixel)")
            if red { drawn += 1 }
        }
        #expect(drawn > 0, "the box shows on no frame, so the check above proves nothing")
        #expect(try Data(contentsOf: folder.appending(path: RecordingPackager.videoFile)) == original)
    }

    /// Marks that cannot be read stop both the export and the keyframes, rather than leave out masks.
    @Test func unreadableMarksWriteNoExportAndNoKeyframes() async throws {
        let folder = try Self.clipFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("{\"schema\":\"lucid.annotations\",\"version\":99}".utf8).write(
            to: folder.appending(path: RecordingAnnotations.fileName))
        await #expect(throws: RecordingExporter.Failure.self) { try await RecordingExporter.export(folder: folder) }
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: RecordingExporter.exportFile).path))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: RecordingExporter.partialFile).path))

        let manifest = try await RecordingPackager.package(
            .init(
                folder: folder, createdAt: Date(timeIntervalSince1970: 1_798_761_600),
                target: .init(kind: .display, name: "Clip"),
                options: .init(size: Self.size, frameRate: 30, systemAudio: false, microphone: false), stoppedEarly: nil
            ))
        #expect(manifest.keyframes == nil)
        #expect(
            manifest.missing.contains {
                $0.hasPrefix("\(RecordingPackager.keyframesFile): Lucid cannot read this recording's marks")
            })
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: RecordingPackager.keyframesFile).path))
    }

    // MARK: - The clip

    /// A folder holding recording.mp4: a white clip with a frame at each of `frameTimes`.
    static func clipFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LucidRedaction-\(UUID().uuidString)")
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
        for time in frameTimes {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.001) }
            #expect(
                adaptor.append(try whiteFrame(), withPresentationTime: CMTime(seconds: time, preferredTimescale: 600)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: clipEnd, preferredTimescale: 600))
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        #expect(writer.status == .completed)
        return folder
    }

    static func whiteFrame() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, size.width, size.height, kCVPixelFormatType_32BGRA, nil, &buffer)
        let pixels = try #require(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(CVPixelBufferGetBaseAddress(pixels), 255, CVPixelBufferGetBytesPerRow(pixels) * size.height)
        CVPixelBufferUnlockBaseAddress(pixels, [])
        return pixels
    }

    /// Every frame of a video with its time, as sRGB pixels.
    static func frames(of url: URL) async throws -> [(time: Double, pixels: PixelBuffer)] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
        reader.add(output)
        reader.startReading()
        var frames: [(Double, PixelBuffer)] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = sample.imageBuffer, let image = RecordingExporter.cgImage(buffer),
                let pixels = PixelBuffer(image)
            else { continue }
            frames.append((sample.presentationTimeStamp.seconds, pixels))
        }
        #expect(reader.status == .completed)
        return frames
    }

    /// Pixels the rectangle touches, worked out from its edges, that still show the white picture.
    static func uncoveredPixels(_ rect: NormalizedRect, in pixels: PixelBuffer) -> Int {
        let w = Double(pixels.width), h = Double(pixels.height)
        var count = 0
        for y in 0..<pixels.height where Double(y + 1) > rect.y * h && Double(y) < rect.maxY * h {
            for x in 0..<pixels.width where Double(x + 1) > rect.x * w && Double(x) < rect.maxX * w {
                let pixel = pixels.pixel(x: x, y: y)
                if (Int(pixel.r) + Int(pixel.g) + Int(pixel.b)) / 3 > 128 { count += 1 }
            }
        }
        return count
    }
}
