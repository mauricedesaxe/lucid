import AVFoundation
import CoreGraphics
import Foundation
import Testing

@testable import LucidKit

/// Camera layouts and the video frame: where the canvas puts the picture and the camera, what project.json keeps, and
/// which marks each exported frame carries.
@MainActor
@Suite(.serialized) struct StudioLayoutTests {
    static let picture = PixelSize(width: 1800, height: 1232)

    /// A bubble sits in its corner, inside the picture by 4% of the picture's shorter side, and takes its size and
    /// shape; a side panel puts the camera beside the picture, never over it.
    @Test func theCanvasPlacesTheBubbleAndTheSidePanel() throws {
        let plain = StudioCanvas(picture: Self.picture, style: nil, camera: nil, resolution: .recording)
        #expect(plain.isPlain && plain.size == PixelSize(width: 1800, height: 1232))

        let bubble = StudioCanvas(
            picture: Self.picture, style: nil,
            camera: CameraLayout(shape: .rectangle, size: 0.25, corner: .topLeft), resolution: .recording)
        let slot = try #require(bubble.camera)
        #expect(abs(slot.height - 0.25 * 1232) < 1e-6 && abs(slot.width - slot.height * 4 / 3) < 1e-6)
        #expect(abs(slot.minX - 0.04 * 1232) < 1e-6 && abs(slot.minY - 0.04 * 1232) < 1e-6)
        #expect(bubble.picture.contains(slot))

        let side = StudioCanvas(
            picture: Self.picture, style: nil, camera: CameraLayout(placement: .side, size: 0.3, corner: .bottomRight),
            resolution: .uhd4K)
        let panel = try #require(side.camera)
        #expect(!panel.intersects(side.picture), "the side panel never covers the picture")
        #expect(panel.minX > side.picture.maxX, "a right-hand panel is right of the picture")
        #expect(side.size.width <= 3840 && side.size.height <= 2160)
        #expect(side.size.width == 3840 || side.size.height == 2160, "the canvas fills the 4K box on one side")
        #expect(abs(panel.height - side.picture.height) < 1e-6)
        #expect(side.background == .charcoal, "a side panel without a frame sits on charcoal")

        let left = StudioCanvas(
            picture: Self.picture, style: nil, camera: CameraLayout(placement: .side, corner: .topLeft),
            resolution: .recording)
        let leftPanel = try #require(left.camera)
        #expect(leftPanel.maxX < left.picture.minX)

        let hidden = StudioCanvas(
            picture: Self.picture, style: nil, camera: CameraLayout(shown: false), resolution: .recording)
        #expect(hidden.camera == nil && hidden.isPlain)
    }

    /// A frame style pads the picture, gives the canvas its shape and fits it in the chosen size, with even sides.
    @Test func theFrameStylePadsAndShapesTheCanvas() {
        let style = FrameStyle(background: .gradient(.ocean), padding: 0.1, aspect: .wide)
        let canvas = StudioCanvas(picture: Self.picture, style: style, camera: nil, resolution: .uhd4K)
        #expect(canvas.size == PixelSize(width: 3840, height: 2160))
        let padding = 0.1 * (1800.0 * 1232).squareRoot() * canvas.scale
        #expect(abs(canvas.picture.minY - padding) < 1, "the picture keeps its padding above and below")
        #expect(abs(canvas.picture.width / canvas.picture.height - 1800.0 / 1232) < 1e-9)
        #expect(abs(canvas.picture.midX - 1920) < 1e-6 && abs(canvas.picture.midY - 1080) < 1e-6)
        let square = StudioCanvas(
            picture: Self.picture, style: FrameStyle(aspect: .square), camera: nil, resolution: .hd1080)
        #expect(square.size == PixelSize(width: 1080, height: 1080))
        let odd = StudioCanvas(
            picture: PixelSize(width: 1001, height: 601), style: nil, camera: nil, resolution: .recording)
        #expect(odd.size.width % 2 == 0 && odd.size.height % 2 == 0)
    }

    /// Hiding the camera over spans joins them; showing it over part of one splits it.
    @Test func theCameraHidesAndShowsPerSpan() {
        var layout = CameraLayout()
        layout = layout.hiding(TimeSpan(start: 10, end: 20)).hiding(TimeSpan(start: 18, end: 25))
        #expect(layout.hidden == [TimeSpan(start: 10, end: 25)])
        layout = layout.showing(TimeSpan(start: 14, end: 16))
        #expect(layout.hidden == [TimeSpan(start: 10, end: 14), TimeSpan(start: 16, end: 25)])
        #expect(!layout.shows(at: 12) && layout.shows(at: 15) && !layout.shows(at: 24.9) && layout.shows(at: 25))
        layout.shown = false
        #expect(!layout.shows(at: 30))
    }

    /// project.json keeps the layout and frame as written, leaves both out while unused, and refuses values outside
    /// their ranges.
    @Test func theProjectKeepsTheLayoutAndFrame() throws {
        var edit = StudioEdit()
        let before = try JSONEncoder().encode(edit)
        #expect(!String(decoding: before, as: UTF8.self).contains("camera"))
        edit.camera = CameraLayout(placement: .side, shape: .square, size: 0.4, corner: .topLeft).hiding(
            TimeSpan(start: 1, end: 2))
        edit.frame = FrameStyle(background: .charcoal, padding: 0.05, cornerRadius: 20, shadow: 0.3, aspect: .standard)
        var project = StudioProject(video: "recording.mp4", made: Date(timeIntervalSince1970: 0))
        project.commit(edit, change: "Layout", at: Date(timeIntervalSince1970: 1))
        let read = try StudioProject.decode(try project.encoded())
        #expect(read == project)
        let text = String(decoding: try project.encoded(), as: UTF8.self)
        #expect(text.contains(#""background" : "solid-charcoal""#))
        for broken in [#""size":0.9"#, #""size":0.1"#] {
            let json =
                #"{"shown":true,"placement":"bubble","shape":"circle","corner":"topLeft","hidden":[],"#
                + broken + "}"
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(CameraLayout.self, from: Data(json.utf8)) }
        }
        let transparent = #"{"background":"transparent","padding":0.1,"cornerRadius":1,"shadow":0,"aspect":"auto"}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(FrameStyle.self, from: Data(transparent.utf8))
        }
    }

    /// Each studio control is one revision that undo takes back.
    @Test func eachLayoutChangeIsARevision() async throws {
        let model = try await StudioExportTests.editorWithCamera()
        defer { try? FileManager.default.removeItem(at: model.recording.folder) }
        #expect(model.cameraLayout == .standard)
        model.setCameraPlacement(.side)
        model.setCameraCorner(.topLeft)
        model.setCameraSize(0.9)
        #expect(model.cameraLayout?.size == CameraLayout.sizes.upperBound)
        model.selection = TimeSpan(start: 5, end: 9)
        model.hideCameraInSelection()
        #expect(model.cameraLayout?.hidden == [TimeSpan(start: 5, end: 9)])
        model.changeFrame("Ocean background") { $0.background = .gradient(.ocean) }
        #expect(model.edit.frame?.background == .gradient(.ocean) && model.edit.frame?.aspect == .wide)
        model.undo()
        #expect(model.edit.frame == nil)
        // The undone frame stays in the file as a revision; the current one is the hidden span.
        let project = try #require(try StudioProject.read(in: model.recording.folder))
        #expect(project.revisions[project.current].change == "Hid the camera 0:05.00–0:09.00")
        #expect(
            project.revisions.map(\.change).suffix(5).dropLast() == [
                "Camera as a side panel", "Camera top left", "Camera size 50%", "Hid the camera 0:05.00–0:09.00",
            ])
    }

    /// Formal verification, bounded check. Rule: every frame of a fixed-rate export carries every mask the edit
    /// shows at any recording moment that frame is on screen for, so a mask is never missing from a frame that shows
    /// what it covers, whatever the trim, cut, speed-up or frame rate.
    ///
    /// Every case is run: each trim start of 0 or 1 s, no cut or a cut of 2–3 s or 2.5–4 s, no speed-up or 4–6 s at
    /// 2 or 4 times, 30 or 60 fps, and every mask from each half second from 0 to 8 s to a quarter, one, three
    /// seconds later or the end, checked on every frame of the output.
    @Test func everyExportFrameCarriesEveryMaskOnScreenDuringIt() {
        var cases = 0
        var framesChecked = 0
        for trim in [0.0, 1] {
            for cut in [nil, TimeSpan(start: 2, end: 3), TimeSpan(start: 2.5, end: 4)] {
                for speed in [nil, 2.0, 4] {
                    let edit = StudioEdit(
                        trimStart: trim, trimEnd: 10, cuts: cut.map { [$0] } ?? [],
                        speeds: speed.map { [SpeedSpan(span: TimeSpan(start: 4, end: 6), rate: $0)] } ?? [])
                    let map = StudioTimeMap(edit: edit, duration: 12)
                    for rate in [30, 60] {
                        for start in stride(from: 0.0, through: 8, by: 0.5) {
                            for length in [0.25, 1, 3, nil] {
                                cases += 1
                                let mask = TimedMark(
                                    mark: StillMark(
                                        shape: .mask(NormalizedRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2), .solid),
                                        color: RGBA(hex: 0x1C1C1E)),
                                    start: start, end: length.map { start + $0 })
                                let scene = StudioScene(
                                    map: map,
                                    marks: map.mapped(
                                        RecordingAnnotations(video: RecordingRedactionOCRTests.video, marks: [mask])),
                                    frames: StudioFrames(edit: edit, track: nil, duration: 12),
                                    canvas: StudioCanvas(
                                        picture: Self.picture, style: nil, camera: nil, resolution: .hd720),
                                    camera: nil, wallpaper: nil, frameRate: rate)
                                let frameLength = 1 / Double(rate)
                                var index = 0
                                while Double(index) * frameLength < map.outputDuration {
                                    let tick = Double(index) * frameLength
                                    index += 1
                                    framesChecked += 1
                                    // The recording moments on screen during this frame, segment by segment.
                                    let covers = map.segments.contains { segment in
                                        let from = max(tick, segment.outputStart)
                                        let to = min(tick + frameLength, segment.outputEnd)
                                        guard to > from else { return false }
                                        let a = segment.source.start + (from - segment.outputStart) * segment.rate
                                        let b = segment.source.start + (to - segment.outputStart) * segment.rate
                                        return a < (mask.end ?? .infinity) && b > mask.start
                                    }
                                    let carried = scene.marks(at: tick).contains { $0.kind == .mask }
                                    if covers && !carried {
                                        Issue.record(
                                            "trim \(trim), cut \(String(describing: cut)), speed \(String(describing: speed)), \(rate) fps: the frame at \(tick) s misses the mask \(mask.start)–\(String(describing: mask.end))"
                                        )
                                        return
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        print("Export frame masks: \(cases) cases, \(framesChecked) frames checked")
    }
}
