import AVFoundation
import CoreGraphics
import Foundation
import Testing
import os

@testable import LucidKit

/// The studio export of a real project: the Export CSV fixture recording with its pointer track, masks over the
/// email and key, ink under the grey line, a camera beside the screen, and an edit keeping 0:14 to 0:20 with a crop,
/// the proposed zooms, a 16:9 ocean background, the camera as a bubble in the bottom-right corner and hidden from
/// 0:16 to 0:17. It is exported at 4K and 60 frames a second.
@MainActor
@Suite(.serialized) struct StudioExportTests {
    /// The camera's solid colour, easy to find on a frame.
    static let cameraColor = (r: UInt8(0), g: UInt8(200), b: UInt8(60))
    static let hidden = TimeSpan(start: 16, end: 17)
    static let style = FrameStyle(background: .gradient(.ocean), padding: 0.06, aspect: .wide)

    /// A silent camera.mp4 of one solid colour, 192 by 108 at 2 frames a second for `duration` seconds.
    static func writeCamera(to url: URL, duration: Double) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 192, AVVideoHeightKey: 108])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 192, kCVPixelBufferHeightKey as String: 108,
            ])
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var frame = 0
        while Double(frame) / 2 < duration {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            let pool = try #require(adaptor.pixelBufferPool)
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            let pixels = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let base = try #require(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
            for row in 0..<108 {
                for column in 0..<192 {
                    let i = row * CVPixelBufferGetBytesPerRow(pixels) + column * 4
                    base[i] = cameraColor.b
                    base[i + 1] = cameraColor.g
                    base[i + 2] = cameraColor.r
                    base[i + 3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            #expect(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 2)))
            frame += 1
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: duration, preferredTimescale: 600))
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            writer.finishWriting { done.resume() }
        }
        #expect(writer.status == .completed)
    }

    /// The fixture folder packaged, with camera.mp4 beside the screen and named in recording.json.
    static func folderWithCamera() async throws -> (URL, RecordingManifest) {
        let folder = try RecordingRedactionOCRTests.folder()
        try await writeCamera(to: folder.appending(path: RecordingPackager.cameraFile), duration: 61.84)
        var manifest = try await RecordingRedactionOCRTests.package(folder)
        manifest.camera = .init(
            file: RecordingPackager.cameraFile, device: "Fixture Camera", width: 192, height: 108, frameRate: 2,
            codec: "h264", fastStart: true)
        try RecordingManifest.encoder().encode(manifest).write(to: folder.appending(path: RecordingManifest.fileName))
        return (folder, manifest)
    }

    static func editorWithCamera() async throws -> RecordingEditorModel {
        let (folder, manifest) = try await folderWithCamera()
        return RecordingEditorModel(recording: LibraryRecording(folder: folder, manifest: manifest))
    }

    /// The real project, written into a fixture folder with a camera.
    static func project() async throws -> URL {
        let (folder, _) = try await folderWithCamera()
        let cursor = try #require(
            Bundle.module.url(forResource: "export-csv-cursor", withExtension: "json", subdirectory: "Fixtures"))
        try FileManager.default.copyItem(at: cursor, to: folder.appending(path: RecordingPackager.cursorFile))
        try StudioZoomGoldenTests.annotations.write(in: folder)
        var edit = try StudioZoomGoldenTests.edit()
        edit.frame = style
        edit.camera = CameraLayout(size: 0.3, corner: .bottomRight).hiding(hidden)
        var project = StudioProject(video: RecordingPackager.videoFile)
        project.commit(edit, change: "Fixture layout")
        try project.write(in: folder)
        return folder
    }

    /// Pixels of the camera's colour inside `rect` of `image`, counting every second pixel each way: at most 1,600 in
    /// an 80 x 80 box.
    static func cameraPixels(in image: CGImage, rect: CGRect) throws -> Int {
        let part = try #require(image.cropping(to: rect.integral))
        // H.264 and the colour conversion move the camera's green a little, so match it loosely: strongly green,
        // unlike the grey picture and the blue backgrounds.
        return try StudioEditTests.count(in: part) { Int($0.g) > 150 && Int($0.r) < 110 && Int($0.b) < 130 }
    }

    /// The 4K60 export: 3840 x 2160, a frame every sixtieth of a second for the 6 s the edit keeps, moov before
    /// mdat, the camera in its corner except while hidden, and beside it the sound, keyframes, marks and export.json.
    /// Then the stage 1 gate again: Apple Vision reads no masked text on any frame or keyframe, though it reads every
    /// secret on the same 4K frame drawn without the masks.
    @Test func aFourK60ExportOfTheFixtureProject() async throws {
        let folder = try await Self.project()
        defer { try? FileManager.default.removeItem(at: folder) }
        let started = Date()
        let export = try await RecordingExporter.export(
            folder: folder, settings: ExportSettings(resolution: .uhd4K, frameRate: 60))
        print("4K60 export of 6 s took \(Date().timeIntervalSince(started)) s")
        #expect(export == folder.appending(path: RecordingExporter.exportFile))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: RecordingExporter.partialFolder).path))

        let asset = AVURLAsset(url: export)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let (size, rate) = try await track.load(.naturalSize, .nominalFrameRate)
        #expect(size == CGSize(width: 3840, height: 2160))
        #expect(abs(rate - 60) < 0.01, "nominal frame rate \(rate)")
        #expect(abs(try await asset.load(.duration).seconds - 6) < 1.0 / 60)
        #expect(try MP4Boxes.isFastStart(export), "moov comes before mdat")
        let frames = try await RecordingRedactionOCRTests.frames(of: export)
        #expect(frames.count == 360)
        for (index, frame) in frames.enumerated() {
            #expect(abs(frame.time - Double(index) / 60) < 0.0005, "frame \(index) at \(frame.time) s")
        }

        let canvas = StudioCanvas(
            picture: StudioLayoutTests.picture, style: Self.style, camera: CameraLayout(size: 0.3),
            resolution: .uhd4K)
        let slot = try #require(canvas.camera)
        let centre = CGRect(x: slot.midX - 40, y: slot.midY - 40, width: 80, height: 80)
        for frame in frames where Int((frame.time * 60).rounded()) % 30 == 0 {
            let source = 14 + frame.time
            let shows = !(Self.hidden.start <= source && source < Self.hidden.end)
            #expect(
                (try Self.cameraPixels(in: frame.image, rect: centre) > 1200) == shows,
                "the camera at \(frame.time) s (recording \(source) s)")
        }
        // The ocean gradient's top-left corner shows past the padding.
        let cornerImage = try #require(frames[0].image.cropping(to: CGRect(x: 4, y: 4, width: 1, height: 1)))
        let corner = try #require(PixelBuffer(cornerImage))
        #expect(corner.pixel(x: 0, y: 0).b > 150 && corner.pixel(x: 0, y: 0).r < 80, "ocean background at the corner")

        let exportFolder = folder.appending(path: RecordingExporter.exportFolder)
        let manifest = try ExportManifest.read(in: exportFolder)
        #expect(manifest.video.width == 3840 && manifest.video.frameRate == 60 && manifest.video.fastStart)
        #expect(manifest.revision == 1 && abs(manifest.duration - 6) < 1.0 / 60)
        let audio = AVURLAsset(url: exportFolder.appending(path: RecordingPackager.audioFile))
        #expect(abs(try await audio.load(.duration).seconds - 6) < 0.1, "audio.m4a follows the edit")
        let keyframes = try #require(manifest.keyframes)
        #expect(keyframes.times.count == 3 && keyframes.times.allSatisfy { $0 < 6 })
        let marks = try #require(try RecordingAnnotations.read(in: exportFolder))
        let ink = try #require(marks.marks.first { $0.id == StudioZoomGoldenTests.ink.id })
        #expect(ink.start == 3 && ink.end == 6, "the ink from 0:17 shows from 3 s of the export to its end")

        for frame in frames {
            let lines = try await RecordingRedactionOCRTests.read(frame.image)
            #expect(RecordingRedactionOCRTests.leaks(lines).isEmpty, "4K frame at \(frame.time) s leaks: \(lines)")
            #expect(
                lines.contains("Monthly report"), "4K frame at \(frame.time) s no longer reads its heading: \(lines)")
        }
        // The same 4K scene without its marks lets Vision read every secret, so reading none above proves the masks
        // hide them.
        let source = AVURLAsset(url: folder.appending(path: RecordingPackager.videoFile))
        let generator = AVAssetImageGenerator(asset: source)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let screen = try await generator.image(at: CMTime(seconds: 15, preferredTimescale: 600)).image
        let edit = try #require(try StudioProject.read(in: folder)).edit
        let length = try await source.load(.duration).seconds
        let unmaskedScene = StudioScene(
            map: StudioTimeMap(edit: edit, duration: length), marks: nil,
            frames: StudioFrames(edit: edit, track: CursorTrack.read(in: folder), duration: length), canvas: canvas,
            camera: nil, wallpaper: nil, frameRate: 60)
        let unmasked = try #require(unmaskedScene.render(screen: screen, camera: nil, at: 1))
        let unmaskedLines = try await RecordingRedactionOCRTests.read(unmasked.image)
        #expect(
            RecordingRedactionOCRTests.leaks(unmaskedLines).count == StillRedactionOCRTests.secrets.count,
            "Vision must read every secret on the unmasked 4K frame, or the gate proves nothing: \(unmaskedLines)")
        for (index, tile) in try RecordingRedactionOCRTests.tiles(in: exportFolder, keyframes).enumerated() {
            let lines = try await RecordingRedactionOCRTests.read(tile.large)
            #expect(RecordingRedactionOCRTests.leaks(lines).isEmpty, "keyframe \(index) leaks: \(lines)")
        }
    }

    /// Cancelling an export stops it and leaves no export folder and no half-written one.
    @Test func cancellingAnExportLeavesNothing() async throws {
        let folder = try await Self.project()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (started, signal) = AsyncStream<Void>.makeStream()
        let written = OSAllocatedUnfairLock(initialState: 0.0)
        let task = Task {
            try await RecordingExporter.export(
                folder: folder, settings: ExportSettings(resolution: .uhd4K, frameRate: 60)
            ) { share in
                written.withLock { $0 = max($0, share) }
                if share > 0.02 { signal.yield() }
            }
        }
        for await _ in started { break }
        let atCancel = written.withLock { $0 }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        // Cancel stops the writing at once: under 1.5% of the 6 s export, about five frames at 60 fps, is written after it.
        #expect(written.withLock { $0 } - atCancel < 0.015)
        for name in [RecordingExporter.exportFolder, RecordingExporter.partialFolder] {
            #expect(!FileManager.default.fileExists(atPath: folder.appending(path: name).path), "\(name) is left")
        }
    }

    /// The studio's Cancel stops its export and says so; the next export runs to the end.
    @Test func theStudioCancelsAndExportsAgain() async throws {
        let model = try await Self.editorWithCamera()
        defer { try? FileManager.default.removeItem(at: model.recording.folder) }
        model.exportSettings = ExportSettings(resolution: .hd720, frameRate: 30)
        let export = Task { await model.export() }
        while (model.exportProgress ?? 0) < 0.01 { try await Task.sleep(for: .milliseconds(20)) }
        model.cancelExport()
        await export.value
        #expect(model.exported == nil && model.exportProgress == nil)
        #expect(model.message == "Export cancelled; nothing was written.")
        await model.export()
        let url = try #require(model.exported)
        let size = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first?.load(.naturalSize)
        #expect(size?.height == 720)
    }
}
