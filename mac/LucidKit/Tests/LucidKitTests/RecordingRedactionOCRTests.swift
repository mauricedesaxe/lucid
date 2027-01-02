import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import LucidKit

/// The stage 1 gate for recordings: no masked text in any export. The fixture is a real Lucid recording of the
/// Export CSV window, 1800 x 1232 and about a minute long; like most screen recordings of a still window it holds
/// very few frames, each on screen for a long time. Its contact line holds an email address and a key-shaped
/// string. Every frame of export.mp4 and every keyframe tile is read back with Apple Vision.
@MainActor
@Suite(.serialized) struct RecordingRedactionOCRTests {
    static let video = AnnotatedVideo(name: RecordingPackager.videoFile, width: 1800, height: 1232)
    /// Where the email and key sit on the fixture, as the masks chosen before that recording placed them.
    static let emailRect = NormalizedRect(x: 0.118, y: 0.268, width: 0.250, height: 0.047)
    static let keyRect = NormalizedRect(x: 0.400, y: 0.268, width: 0.304, height: 0.047)
    /// Ink under the grey line, drawn while one frame is held, so the export cuts that frame.
    static let ink = TimedMark(
        mark: StillMark(
            shape: .ink(InkStroke([NormalizedPoint(x: 0.06, y: 0.45), NormalizedPoint(x: 0.5, y: 0.48)])!),
            color: RGBA(hex: 0xFF3B30)),
        start: 17, end: 45)

    static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LucidRecordingOCR-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fixture = try #require(
            Bundle.module.url(
                forResource: "window-export-csv-recording", withExtension: "mp4", subdirectory: "Fixtures"))
        try FileManager.default.copyItem(at: fixture, to: folder.appending(path: RecordingPackager.videoFile))
        return folder
    }

    /// Every frame of `url`, with the time it starts.
    static func frames(of url: URL) async throws -> [(time: Double, image: CGImage)] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        reader.startReading()
        var frames: [(Double, CGImage)] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = sample.imageBuffer, let image = RecordingExporter.cgImage(buffer) else { continue }
            frames.append((sample.presentationTimeStamp.seconds, image))
        }
        #expect(reader.status == .completed)
        return frames
    }

    /// Each keyframe tile as it is, and made 4 times larger for Vision.
    static func tiles(in folder: URL, _ keyframes: RecordingManifest.Keyframes) throws -> [(
        tile: CGImage, large: CGImage
    )] {
        let data = try Data(contentsOf: folder.appending(path: keyframes.file))
        let sheet = try #require(
            CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        return try keyframes.times.indices.map { index in
            let rect = CGRect(
                x: index % keyframes.columns * keyframes.tileWidth, y: index / keyframes.columns * keyframes.tileHeight,
                width: keyframes.tileWidth, height: keyframes.tileHeight)
            let tile = try #require(sheet.cropping(to: rect))
            let context = try #require(
                CGContext(
                    data: nil, width: tile.width * 4, height: tile.height * 4, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.interpolationQuality = .high
            context.draw(tile, in: CGRect(x: 0, y: 0, width: tile.width * 4, height: tile.height * 4))
            return (tile, try #require(context.makeImage()))
        }
    }

    /// Pixels inside `rect`, a pixel in from its edges, bright enough to be the fixture's text.
    static func textPixels(_ rect: NormalizedRect, in image: CGImage) throws -> Int {
        let pixels = try #require(PixelBuffer(image))
        let w = Double(pixels.width), h = Double(pixels.height)
        var count = 0
        for y in Int(rect.y * h) + 1..<Int(rect.maxY * h) - 1 {
            for x in Int(rect.x * w) + 1..<Int(rect.maxX * w) - 1 {
                let pixel = pixels.pixel(x: x, y: y)
                if (Int(pixel.r) + Int(pixel.g) + Int(pixel.b)) / 3 > 120 { count += 1 }
            }
        }
        return count
    }

    static func package(_ folder: URL) async throws -> RecordingManifest {
        try await RecordingPackager.package(
            .init(
                folder: folder, createdAt: Date(timeIntervalSince1970: 1_798_845_073),
                target: .init(kind: .window, name: "Lucid fixture: Export CSV"),
                options: .init(
                    size: CaptureSize(width: 1800, height: 1232), frameRate: 60, systemAudio: true, microphone: false),
                stoppedEarly: nil))
    }

    static func read(_ image: CGImage) async throws -> [String] { try await StillRedactionOCRTests.read(image) }
    static func leaks(_ lines: [String]) -> [String] { StillRedactionOCRTests.leaks(lines) }

    @Test func visionReadsTheSecretsWhenNothingIsMasked() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try RecordingAnnotations(video: Self.video, marks: [Self.ink]).write(in: folder)
        for frame in try await Self.frames(of: try await RecordingExporter.export(folder: folder)) {
            let lines = try await Self.read(frame.image)
            #expect(
                Self.leaks(lines).count == StillRedactionOCRTests.secrets.count, "frame at \(frame.time) s: \(lines)")
        }
        // Keyframe text is about 5 pixels tall, too small for Vision to read every time, so on the tiles the
        // gate also counts the text's pixels under the solid mask.
        let keyframes = try #require(try await Self.package(folder).keyframes)
        var tilesRead = 0
        for (index, tile) in try Self.tiles(in: folder, keyframes).enumerated() {
            if !Self.leaks(try await Self.read(tile.large)).isEmpty { tilesRead += 1 }
            #expect(
                try Self.textPixels(Self.emailRect, in: tile.tile) > 20,
                "unmasked keyframe \(index) shows no email text to hide")
        }
        #expect(tilesRead > 0, "Vision reads a secret on no unmasked keyframe, so reading them proves nothing")
        print("Vision read a secret on \(tilesRead) of \(keyframes.times.count) unmasked keyframes")
    }

    /// Masks chosen before recording cover it all; one added after recording hides the key with pixels.
    @Test func noExportOrKeyframeCarriesMaskedText() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = try Data(contentsOf: folder.appending(path: RecordingPackager.videoFile))
        try RecordingAnnotations(
            video: Self.video,
            marks: [
                TimedMark(
                    mark: StillMark(shape: .mask(Self.emailRect, .solid), color: RGBA(hex: 0x1C1C1E)), start: 0,
                    end: nil),
                TimedMark(
                    mark: StillMark(shape: .mask(Self.keyRect, .pixelate), color: RGBA(hex: 0x1C1C1E)), start: 0,
                    end: nil),
                Self.ink,
            ]
        ).write(in: folder)
        let frames = try await Self.frames(of: try await RecordingExporter.export(folder: folder))
        #expect(frames.count >= 4, "the held frame is cut where the ink starts and ends: \(frames.map(\.time))")
        for frame in frames {
            let lines = try await Self.read(frame.image)
            #expect(Self.leaks(lines).isEmpty, "export frame at \(frame.time) s leaks masked text: \(lines)")
            #expect(
                StillRedactionOCRTests.readsLabel(lines),
                "export frame at \(frame.time) s no longer reads Export CSV: \(lines)")
        }
        let keyframes = try #require(try await Self.package(folder).keyframes)
        let tiles = try Self.tiles(in: folder, keyframes)
        #expect(tiles.count == keyframes.times.count)
        for (index, tile) in tiles.enumerated() {
            let lines = try await Self.read(tile.large)
            #expect(
                Self.leaks(lines).isEmpty,
                "keyframe \(index) at \(keyframes.times[index]) s leaks masked text: \(lines)")
            #expect(
                try Self.textPixels(Self.emailRect, in: tile.tile) == 0,
                "keyframe \(index) shows email text under its mask")
        }
        #expect(try Data(contentsOf: folder.appending(path: RecordingPackager.videoFile)) == original)
    }

    /// A mask for part of the recording hides the email on every frame shown during that part.
    @Test func aMaskForPartOfTheRecordingHidesItThen() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try RecordingAnnotations(
            video: Self.video,
            marks: [
                TimedMark(
                    mark: StillMark(shape: .mask(Self.emailRect, .solid), color: RGBA(hex: 0x1C1C1E)), start: 20,
                    end: 40)
            ]
        ).write(in: folder)
        let frames = try await Self.frames(of: try await RecordingExporter.export(folder: folder))
        for (index, frame) in frames.enumerated() {
            let until = index + 1 < frames.count ? frames[index + 1].time : 61.84
            let masked = frame.time < 40 && until > 20
            let text = try await Self.read(frame.image).joined(separator: " ").lowercased()
            #expect(text.contains("sam.example") == !masked, "frame \(frame.time)–\(until) s: \(text)")
        }
    }
}
