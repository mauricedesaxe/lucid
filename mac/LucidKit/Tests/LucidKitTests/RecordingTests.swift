import CoreGraphics
import CoreMedia
import Foundation
import Testing

@testable import LucidKit

@Suite struct CaptureSizeTests {
    @Test(arguments: [
        // A 5K display records at 4K.
        (CGSize(width: 2560, height: 1440), 2.0, CaptureSize(width: 3840, height: 2160)),
        // A MacBook Pro's built-in 3456x2234 display is past 2160 on its short side, so it scales by 2160 / 2234.
        (CGSize(width: 1728, height: 1117), 2.0, CaptureSize(width: 3340, height: 2160)),
        // A small window keeps its full pixel size.
        (CGSize(width: 800, height: 601), 2.0, CaptureSize(width: 1600, height: 1202)),
        // A portrait window fits 2160 on its short side and 3840 on its long side.
        (CGSize(width: 1200, height: 2400), 2.0, CaptureSize(width: 1920, height: 3840)),
        // Odd pixel sizes round down to even.
        (CGSize(width: 333, height: 201), 1.0, CaptureSize(width: 332, height: 200)),
    ])
    func sizeIsTheSourcesPixelsUpTo4K(points: CGSize, scale: Double, expected: CaptureSize) {
        #expect(CaptureSize(points: points, scale: scale) == expected)
    }

    @Test func noSizePasses4K() {
        for width in stride(from: 100.0, through: 8000, by: 97) {
            for height in stride(from: 100.0, through: 8000, by: 89) {
                let size = CaptureSize(points: CGSize(width: width, height: height), scale: 2)
                #expect(max(size.width, size.height) <= 3840 && min(size.width, size.height) <= 2160)
                #expect(size.width % 2 == 0 && size.height % 2 == 0)
            }
        }
    }
}

@Suite struct CursorTrackTests {
    @Test func eventsDuringAPauseAreLeftOutAndLaterOnesMoveUp() {
        var timeline = RecordingTimeline(start: CMTime(hostSeconds: 100))
        timeline.pause(at: CMTime(hostSeconds: 102))
        timeline.resume(at: CMTime(hostSeconds: 105))
        var events = CursorEvents()
        events.move(to: CGPoint(x: 1, y: 2), at: CMTime(hostSeconds: 99))
        events.move(to: CGPoint(x: 3, y: 4), at: CMTime(hostSeconds: 101))
        events.click(.left, .down, at: CGPoint(x: 5, y: 6), host: CMTime(hostSeconds: 103))
        events.click(.left, .up, at: CGPoint(x: 7, y: 8), host: CMTime(hostSeconds: 106))
        events.key(.keyDown, at: CMTime(hostSeconds: 101.5))
        events.key(.keyDown, at: CMTime(hostSeconds: 104))
        events.key(.keyDown, at: CMTime(hostSeconds: 105.25))
        events.key(.keyUp, at: CMTime(hostSeconds: 105.5))
        let track = events.track(
            timeline: timeline, sources: [(CMTime(hostSeconds: 100), CGRect(x: 0, y: 0, width: 10, height: 10))],
            typingAvailable: true)
        #expect(track.moves == [.init(t: 1, x: 3, y: 4)])
        #expect(track.clicks == [.init(t: 3, x: 7, y: 8, button: .left, phase: .up)])
        // 101.5 and 105.25 are 1.5 s and 2.25 s of recording time: one burst.
        #expect(track.typing == [TypingBurst(start: 1.5, end: 2.25)])
        #expect(track.sources == [.init(t: 0, x: 0, y: 0, width: 10, height: 10)])
    }

    @Test func theTrackRoundTripsThroughJSON() throws {
        let track = CursorTrack(
            sources: [.init(t: 0, x: 10, y: 20, width: 300, height: 200)],
            moves: [.init(t: 0.5, x: 11, y: 21)],
            clicks: [.init(t: 0.75, x: 11, y: 21, button: .right, phase: .down)],
            typing: [TypingBurst(start: 1, end: 2)],
            typingAvailable: false)
        let data = try RecordingManifest.encoder().encode(track)
        #expect(try JSONDecoder().decode(CursorTrack.self, from: data) == track)
    }
}

@Suite struct MP4BoxesTests {
    func file(_ boxes: [(String, Int)]) throws -> URL {
        var data = Data()
        for (type, size) in boxes {
            data.append(contentsOf: withUnsafeBytes(of: UInt32(size).bigEndian, Array.init))
            data.append(contentsOf: Array(type.utf8))
            data.append(Data(count: size - 8))
        }
        let url = FileManager.default.temporaryDirectory.appending(path: "boxes-\(UUID().uuidString).mp4")
        try data.write(to: url)
        return url
    }

    @Test func moovBeforeMdatIsFastStart() throws {
        let url = try file([("ftyp", 16), ("moov", 40), ("mdat", 64)])
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try MP4Boxes.topLevel(of: url) == ["ftyp", "moov", "mdat"])
        #expect(try MP4Boxes.isFastStart(url))
    }

    @Test func moovAfterMdatIsNot() throws {
        let url = try file([("ftyp", 16), ("mdat", 64), ("moov", 40)])
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try !MP4Boxes.isFastStart(url))
    }

    @Test func aBoxRunningPastTheEndIsReported() throws {
        let url = try file([("ftyp", 16)])
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0, 0, 0, 4, 0x6d, 0x6f, 0x6f, 0x76]))
        try handle.close()
        #expect(throws: MP4Boxes.Failure.truncated(offset: 16)) { try MP4Boxes.topLevel(of: url) }
    }
}

@Suite struct RecordingMessageTests {
    @Test func aDescriptionWithoutAFullStopEndsAsASentence() {
        let failure = RecordingWriter.Failure.writer("The operation could not be completed")
        #expect(
            RecordingController.message(for: failure)
                == "Lucid could not write the video: The operation could not be completed.")
        #expect(RecordingController.message(for: RecordingWriter.Failure.notStarted) == "The recording never started.")
    }
}
