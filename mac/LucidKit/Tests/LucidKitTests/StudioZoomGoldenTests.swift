import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import LucidKit

/// Auto-zoom, crop and the drawn pointer on the real Export CSV fixture recording. The pointer track in
/// `export-csv-cursor.json` is written for the fixture in cursor.json's format: the pointer moves to the Export CSV
/// button, clicks it at 0:17, moves to the grey line and types from 0:18.8 to 0:19.6.
///
/// The edit keeps 0:14 to 0:20, crops a little off each side and takes the zooms Lucid proposes from that track.
@MainActor
@Suite(.serialized) struct StudioZoomGoldenTests {
    static let duration = StudioEditTests.duration
    /// The Export CSV button's centre on the fixture, as a fraction of the picture.
    static let button = NormalizedPoint(x: 93.0 / 900, y: 220.0 / 616)
    static let crop = NormalizedRect(x: 0.02, y: 0.03, width: 0.95, height: 0.95)
    // Fixed ids: a pixelate mask seeds its blocks from its id, so a fresh id would change the golden each run.
    static let mask = TimedMark(
        mark: StillMark(
            id: UUID(uuid: (0x5A, 0x1D, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 1)),
            shape: .mask(RecordingRedactionOCRTests.emailRect, .solid), color: RGBA(hex: 0x1C1C1E)),
        start: 0)
    static let keyMask = TimedMark(
        mark: StillMark(
            id: UUID(uuid: (0x5A, 0x1D, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 2)),
            shape: .mask(RecordingRedactionOCRTests.keyRect, .pixelate), color: RGBA(hex: 0x1C1C1E)),
        start: 0)
    static let ink = RecordingRedactionOCRTests.ink

    static func track() throws -> CursorTrack {
        let url = try #require(
            Bundle.module.url(forResource: "export-csv-cursor", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(CursorTrack.self, from: Data(contentsOf: url))
    }

    static func edit() throws -> StudioEdit {
        var edit = StudioEdit(trimStart: 14, trimEnd: 20, crop: crop)
        edit.zooms = ZoomProposals.propose(from: try track(), duration: duration)
        return edit
    }

    static var annotations: RecordingAnnotations {
        RecordingAnnotations(video: RecordingRedactionOCRTests.video, marks: [mask, keyMask, ink])
    }

    /// The fixture's frame shown at recording time `time`.
    static func frame(at time: Double) async throws -> CGImage {
        let url = try #require(
            Bundle.module.url(
                forResource: "window-export-csv-recording", withExtension: "mp4", subdirectory: "Fixtures"))
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
    }

    /// The click and the typing after it become one zoom on the button, from 0.8 s before the click to 1.2 s after
    /// the typing.
    @Test func theClickAndTheTypingAfterItAreProposedAsOneZoomOnTheButton() throws {
        let zooms = ZoomProposals.propose(from: try Self.track(), duration: Self.duration)
        #expect(zooms.count == 1)
        let zoom = try #require(zooms.first)
        #expect(abs(zoom.span.start - 16.2) < 1e-9 && abs(zoom.span.end - 20.8) < 1e-9)
        #expect(abs(zoom.focus.x - Self.button.x) < 1e-3 && abs(zoom.focus.y - Self.button.y) < 1e-3)
        #expect(zoom.level == 2 && zoom.easing == .smooth && !zoom.followsCursor)
    }

    /// Presses far apart in time get a zoom each; one apart on the picture is followed; typing with no press before
    /// it follows the pointer; a press outside the picture is not zoomed on.
    @Test func eachGroupOfPressesAndEachTypingBurstGetsAZoom() {
        let window = CursorTrack.SourceFrame(t: 0, x: 0, y: 0, width: 1000, height: 500)
        func press(_ t: Double, at x: Double, _ y: Double) -> CursorTrack.Click {
            CursorTrack.Click(t: t, x: x, y: y, button: .left, phase: .down)
        }
        let track = CursorTrack(
            sources: [window], moves: [CursorTrack.PointerSample(t: 0, x: 500, y: 250)],
            clicks: [
                press(5, at: 100, 100), press(6, at: 110, 100), press(20, at: 100, 100), press(22, at: 900, 400),
                press(40, at: 1500, 100),
            ],
            typing: [TypingBurst(start: 50, end: 53)], typingAvailable: true)
        let zooms = ZoomProposals.propose(from: track, duration: 60)
        #expect(zooms.map { [$0.span.start, $0.span.end] } == [[4.2, 7.8], [19.2, 23.8], [49.4, 54.2]])
        #expect(zooms.map(\.followsCursor) == [false, true, true])
        #expect(abs(zooms[0].focus.x - 0.105) < 1e-9 && abs(zooms[0].focus.y - 0.2) < 1e-9)
    }

    /// Before the zoom, a quarter of the way through easing in, where smooth and linear easing differ, at the click
    /// with its ring and the ink, and zoomed while typing.
    @Test(arguments: [16.0, 16.35, 17.05, 19.0])
    func framesMatchTheirGolden(time: Double) async throws {
        let frames = StudioFrames(edit: try Self.edit(), track: try Self.track(), duration: Self.duration)
        let drawn = try #require(
            StudioFrameRenderer.render(
                try await Self.frame(at: time), at: time, marks: Self.annotations.marks(from: time, to: time),
                frames: frames, size: PixelSize(width: 900, height: 616)))
        let name = "zoom-\(Int((time * 100).rounded()))"
        if StillGoldenTests.recording {
            try #require(StillRenderer.pngData(drawn, scale: 1)).write(
                to: StillGoldenTests.sourceGoldens.appending(path: name + ".png"))
            Issue.record("Recorded \(name).png; unset LUCID_RECORD_GOLDENS and run again.")
            return
        }
        let url = try #require(
            Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Goldens"), "no golden \(name).png"
        )
        let expected = try #require(
            CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        let comparison = PerceptualComparison(
            try #require(PixelBuffer(drawn.image)), try #require(PixelBuffer(expected)))
        #expect(
            comparison.matches,
            "\(name): \(comparison.differing) pixels differ (allowed \(comparison.allowed)), mean ΔE \(comparison.meanDeltaE)"
        )
    }

    /// export.mp4 plays the 6 kept seconds at 30 frames a second while the zoom or pointer moves, keeps the email
    /// hidden on every frame, and draws each frame as the frame renderer does.
    @Test func theExportZoomsCropsAndDrawsThePointerWithTheEmailHidden() async throws {
        let folder = try RecordingRedactionOCRTests.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try await RecordingRedactionOCRTests.package(folder)
        let cursor = try #require(
            Bundle.module.url(forResource: "export-csv-cursor", withExtension: "json", subdirectory: "Fixtures"))
        try FileManager.default.copyItem(at: cursor, to: folder.appending(path: RecordingPackager.cursorFile))
        try Self.annotations.write(in: folder)
        let edit = try Self.edit()
        var project = StudioProject(video: RecordingPackager.videoFile)
        project.commit(edit, change: "Fixture zoom")
        try project.write(in: folder)

        let export = try await RecordingExporter.export(folder: folder)
        let frames = try await RecordingRedactionOCRTests.frames(of: export)
        // The zoom eases in from 0:16.2 to 0:16.8, 2.2 s to 2.8 s into the export: a frame every 30th of a second
        // there, and none added where nothing moves, so the 6 s take fewer than 180.
        let easing = frames.map(\.time).filter { (2.2...2.8).contains($0) }
        #expect(easing.count >= 17, "\(easing.count) frames while the zoom eases in")
        #expect(zip(easing, easing.dropFirst()).allSatisfy { $1 - $0 <= 1.0 / 30 + 0.002 })
        // From 0:14.5 to 0:16, before the zoom, only the pointer moves: it too gets a frame every 30th of a second.
        let pointing = frames.map(\.time).filter { (0.5...2.0).contains($0) }
        #expect(pointing.count >= 44, "\(pointing.count) frames while only the pointer moves")
        #expect(zip(pointing, pointing.dropFirst()).allSatisfy { $1 - $0 <= 1.0 / 30 + 0.002 })
        #expect(frames.count < 6 * 30, "\(frames.count) frames for 6 s with still stretches")
        let studio = StudioFrames(edit: edit, track: try Self.track(), duration: Self.duration)
        for frame in frames {
            let time = 14 + frame.time
            let corner = studio.framing.output(
                NormalizedPoint(x: RecordingRedactionOCRTests.emailRect.x, y: RecordingRedactionOCRTests.emailRect.y),
                at: time, width: 1, height: 1)
            let far = studio.framing.output(
                NormalizedPoint(
                    x: RecordingRedactionOCRTests.emailRect.maxX, y: RecordingRedactionOCRTests.emailRect.maxY),
                at: time, width: 1, height: 1)
            let x = max(0, corner.x), y = max(0, corner.y)
            let shown = NormalizedRect(x: x, y: y, width: min(1, far.x) - x, height: min(1, far.y) - y)
            guard shown.width > 0.01, shown.height > 0.01 else { continue }
            #expect(
                try RecordingRedactionOCRTests.textPixels(shown, in: frame.image) == 0,
                "the email shows at \(frame.time) s")
        }
        for wanted in [3.05, 5.0] {
            let frame = try #require(frames.min { abs($0.time - wanted) < abs($1.time - wanted) })
            #expect(RecordingRedactionOCRTests.leaks(try await RecordingRedactionOCRTests.read(frame.image)).isEmpty)
            let time = 14 + frame.time
            let reference = try #require(
                StudioFrameRenderer.render(
                    try await Self.frame(at: time), at: time, marks: Self.annotations.marks(from: time, to: time),
                    frames: studio, size: PixelSize(width: 1800, height: 1232)))
            let a = try #require(PixelBuffer(frame.image)), b = try #require(PixelBuffer(reference.image))
            let difference =
                zip(a.bytes, b.bytes).enumerated().reduce(0.0) { sum, pair in
                    pair.offset % 4 == 3 ? sum : sum + Double(abs(Int(pair.element.0) - Int(pair.element.1)))
                } / Double(a.width * a.height * 3)
            // A frame zoomed or cropped wrongly differs by tens; H.264 alone moves a few levels.
            #expect(difference < 8, "the exported frame at \(frame.time) s differs by \(difference) on average")
        }
    }

    /// The studio's player frames each moment by the recording time it plays, as export does: 3.05 s into the
    /// edit plays 0:17.05, zoomed on the button with the click ring.
    @Test func thePlayerDrawsEachFrameAtTheRecordingMomentItPlays() async throws {
        let url = try #require(
            Bundle.module.url(
                forResource: "window-export-csv-recording", withExtension: "mp4", subdirectory: "Fixtures"))
        let edit = try Self.edit()
        let map = StudioTimeMap(edit: edit, duration: Self.duration)
        let studio = StudioFrames(edit: edit, track: try Self.track(), duration: Self.duration)
        let parts = try await RecordingEditorModel.playback(
            of: url, map: map, marks: map.mapped(Self.annotations), frames: studio)
        let generator = AVAssetImageGenerator(asset: parts.composition)
        generator.videoComposition = parts.video
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let played = try await generator.image(at: CMTime(seconds: 3.05, preferredTimescale: 600)).image
        let time = map.source(at: 3.05)
        let reference = try #require(
            StudioFrameRenderer.render(
                try await Self.frame(at: time), at: time, marks: Self.annotations.marks(from: time, to: time),
                frames: studio, size: PixelSize(width: played.width, height: played.height)))
        let a = try #require(PixelBuffer(played)), b = try #require(PixelBuffer(reference.image))
        let difference =
            zip(a.bytes, b.bytes).enumerated().reduce(0.0) { sum, pair in
                pair.offset % 4 == 3 ? sum : sum + Double(abs(Int(pair.element.0) - Int(pair.element.1)))
            } / Double(a.width * a.height * 3)
        // A frame framed at the output time instead differs by about 12; decoding alone moves a few levels.
        #expect(difference < 8, "the played frame differs by \(difference) on average")
    }

    /// Auto Zoom proposes from the recording's cursor.json, and each change to the picked zoom is a revision that
    /// undo takes back and reopening keeps.
    @Test func eachZoomChangeIsARevision() async throws {
        let first = try await RecordingEditorTests.editor()
        let folder = first.recording.folder
        defer { try? FileManager.default.removeItem(at: folder) }
        let cursor = try #require(
            Bundle.module.url(forResource: "export-csv-cursor", withExtension: "json", subdirectory: "Fixtures"))
        try FileManager.default.copyItem(at: cursor, to: folder.appending(path: RecordingPackager.cursorFile))
        let model = RecordingEditorModel(recording: first.recording)
        model.proposeZooms()
        let proposed = try #require(model.zoom)
        #expect(model.edit.zooms == [proposed] && proposed.span.start == 16.2)
        model.setZoomLevel(3)
        model.setZoomEasing(.linear)
        model.setZoomFollowsCursor(true)
        model.setZoomDuration(2)
        #expect(model.zoom?.level == 3 && model.zoom?.easing == .linear && model.zoom?.followsCursor == true)
        #expect(model.zoom?.span == TimeSpan(start: 16.2, end: 18.2))
        model.setZoomDuration(0.2)
        #expect(model.zoom?.span.length == 2, "a zoom shorter than half a second is refused")
        model.undo()
        #expect(model.zoom?.followsCursor == true && model.zoom?.span.end == 20.8)
        model.setZoomSpan(start: 15)
        model.selection = TimeSpan(start: 30, end: 33)
        model.zoomSelection()
        #expect(model.edit.zooms.count == 2 && model.zoom?.span == TimeSpan(start: 30, end: 33))
        model.crop(output: NormalizedRect(x: 0.1, y: 0.1, width: 0.5, height: 0.3))
        let crop = try #require(model.edit.crop)
        #expect(abs(crop.x - 0.1) < 1e-9 && crop.y == 0 && crop.width == 0.5 && crop.height == 0.5)
        model.setCursor(CursorStyle(shown: true, smoothed: false))
        let project = try #require(try StudioProject.read(in: folder))
        #expect(project.revisions.count == 10 && project.edit == model.edit)
        #expect(RecordingEditorModel(recording: model.recording).edit == model.edit)
    }
}
