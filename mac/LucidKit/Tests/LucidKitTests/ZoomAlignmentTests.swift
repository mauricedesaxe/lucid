import AVFoundation
import CoreGraphics
import Foundation
import Testing

@testable import LucidKit

/// The stage 2 gate: marks stay on what they mark after zoom. Rule: for any crop, any zooms (level, span, focus,
/// easing, following the pointer or not) and any trim, cut and speed-up, at every output moment a mark shows exactly
/// when the recording moment it marks is playing, and then its centre is within 1 output pixel of the centre of the
/// picture content it was placed on, in a 4K output.
///
/// A seeded property test: each case builds a random edit over the real Export CSV fixture's geometry (1800 x 1232
/// pixels, a window of 900 x 616 points) and a random pointer track, picks an output moment, paints a small target
/// into the fixture's real frame, and draws a circle mark around the same point. Both go through the frame renderer
/// export and playback use, at 3156 x 2160, the fixture's shape at 4K height, and the two centres are measured.
@Suite struct ZoomAlignmentTests {
    static let seed: UInt64 = 0x51D_2027
    static let cases = 120
    static let output = PixelSize(width: 3156, height: 2160)
    static let duration = 61.84
    static let window = CursorTrack.SourceFrame(t: 0, x: 300, y: 200, width: 900, height: 616)
    static let targetColor = (r: UInt8(0), g: UInt8(255), b: UInt8(255))
    static let markColor = RGBA(hex: 0xFF00FF)

    /// A small deterministic generator, so every run tries the same cases.
    struct Generator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
        mutating func between(_ low: Double, _ high: Double) -> Double { low + (high - low) * unit() }
        mutating func chance(_ p: Double) -> Bool { unit() < p }
    }

    /// One frame of the real fixture recording.
    static func fixtureFrame() async throws -> CGImage {
        let url = try #require(
            Bundle.module.url(
                forResource: "window-export-csv-recording", withExtension: "mp4", subdirectory: "Fixtures"))
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(seconds: 17, preferredTimescale: 600)).image
    }

    /// A pointer wandering over the window, pressed now and then, as a recording's cursor.json holds it.
    static func track(_ random: inout Generator) -> CursorTrack {
        var moves: [CursorTrack.PointerSample] = []
        var clicks: [CursorTrack.Click] = []
        var x = window.x + window.width / 2, y = window.y + window.height / 2
        var t = 0.0
        while t < duration {
            x = min(max(x + random.between(-40, 40), window.x - 20), window.x + window.width + 20)
            y = min(max(y + random.between(-30, 30), window.y - 20), window.y + window.height + 20)
            moves.append(CursorTrack.PointerSample(t: t, x: x, y: y))
            if random.chance(0.01) { clicks.append(CursorTrack.Click(t: t, x: x, y: y, button: .left, phase: .down)) }
            t += random.between(0.01, 0.2)
        }
        return CursorTrack(sources: [window], moves: moves, clicks: clicks, typing: [], typingAvailable: false)
    }

    /// A random edit: maybe a trim, a cut and a sped-up part, maybe a crop, and up to three zooms.
    static func edit(_ random: inout Generator) -> StudioEdit {
        var edit = StudioEdit()
        if random.chance(0.5) { edit.trimStart = random.between(0, 10) }
        if random.chance(0.5) { edit.trimEnd = random.between(45, duration) }
        if random.chance(0.5) {
            let start = random.between(12, 25)
            edit.cuts = [TimeSpan(start: start, end: start + random.between(1, 8))]
        }
        if random.chance(0.5) {
            let start = random.between(30, 38)
            edit.speeds = [SpeedSpan(span: TimeSpan(start: start, end: start + random.between(1, 6)), rate: 2)]
        }
        if random.chance(0.6) {
            let side = random.between(StudioEdit.smallestCrop, 0.95)
            edit.crop = NormalizedRect(
                x: random.between(0, 1 - side), y: random.between(0, 1 - side), width: side, height: side)
        }
        var start = random.between(0, 8)
        for _ in 0..<Int(random.between(0, 3.99)) {
            let length = random.between(ZoomSegment.shortest, 14)
            edit.zooms.append(
                ZoomSegment(
                    span: TimeSpan(start: start, end: min(duration, start + length)),
                    level: random.between(ZoomSegment.levels.lowerBound, ZoomSegment.levels.upperBound),
                    focus: NormalizedPoint(x: random.unit(), y: random.unit()),
                    easing: ZoomEasing.allCases[Int(random.next() % 3)], followsCursor: random.chance(0.4)))
            start += length + random.between(0, 6)
            if start >= duration - 1 { break }
        }
        return edit
    }

    /// The centre of the magenta drawn in `image` near `around`, each pixel weighed by how much of it is magenta over
    /// the grey picture, so a ring a few pixels wide counts its antialiased edges too.
    static func magentaCentre(in image: CGImage, around: CGPoint, reach: Double) throws -> CGPoint? {
        let lowX = max(0, Int(around.x - reach)), highX = min(image.width, Int(around.x + reach))
        let lowY = max(0, Int(around.y - reach)), highY = min(image.height, Int(around.y + reach))
        guard highX > lowX, highY > lowY,
            let part = image.cropping(to: CGRect(x: lowX, y: lowY, width: highX - lowX, height: highY - lowY))
        else { return nil }
        let pixels = try #require(PixelBuffer(part))
        var sumX = 0.0, sumY = 0.0, total = 0.0
        pixels.bytes.withUnsafeBufferPointer { bytes in
            for y in 0..<pixels.height {
                for x in 0..<pixels.width {
                    let i = (y * pixels.width + x) * 4
                    let weight = max(0, Double(min(bytes[i], bytes[i + 2])) - Double(bytes[i + 1])) / 255
                    guard weight > 0.05 else { continue }
                    sumX += (Double(lowX + x) + 0.5) * weight
                    sumY += (Double(lowY + y) + 0.5) * weight
                    total += weight
                }
            }
        }
        return total > 0 ? CGPoint(x: sumX / total, y: sumY / total) : nil
    }

    /// The centre of the pixels near `around` that are `color`, or nil when there are none.
    static func centre(
        of color: (r: UInt8, g: UInt8, b: UInt8), in image: CGImage, around: CGPoint, reach: Double
    ) throws -> CGPoint? {
        let lowX = max(0, Int(around.x - reach)), highX = min(image.width, Int(around.x + reach))
        let lowY = max(0, Int(around.y - reach)), highY = min(image.height, Int(around.y + reach))
        guard highX > lowX, highY > lowY,
            let part = image.cropping(to: CGRect(x: lowX, y: lowY, width: highX - lowX, height: highY - lowY))
        else { return nil }
        let pixels = try #require(PixelBuffer(part))
        var sumX = 0.0, sumY = 0.0, count = 0.0
        pixels.bytes.withUnsafeBufferPointer { bytes in
            for y in 0..<pixels.height {
                for x in 0..<pixels.width {
                    let i = (y * pixels.width + x) * 4
                    if abs(Int(bytes[i]) - Int(color.r)) < 40, abs(Int(bytes[i + 1]) - Int(color.g)) < 40,
                        abs(Int(bytes[i + 2]) - Int(color.b)) < 40
                    {
                        sumX += Double(lowX + x) + 0.5
                        sumY += Double(lowY + y) + 0.5
                        count += 1
                    }
                }
            }
        }
        return count > 0 ? CGPoint(x: sumX / count, y: sumY / count) : nil
    }

    /// `frame` with a filled square of the target colour `side` pixels wide centred on `point`.
    static func painted(_ frame: CGImage, at point: NormalizedPoint, side: Double) throws -> CGImage {
        let context = try #require(
            CGContext(
                data: nil, width: frame.width, height: frame.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: StillRenderer.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let width = Double(frame.width), height = Double(frame.height)
        context.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0, green: 1, blue: 1, alpha: 1))
        context.fill(
            CGRect(x: point.x * width - side / 2, y: (1 - point.y) * height - side / 2, width: side, height: side))
        return try #require(context.makeImage())
    }

    @Test func everyMarkStaysWithinOnePixelOfItsTargetAt4K() async throws {
        let frame = try await Self.fixtureFrame()
        #expect(frame.width == 1800 && frame.height == 1232)
        var random = Generator(state: Self.seed)
        var shownCases = 0
        var worst = 0.0
        for index in 0..<Self.cases {
            let edit = Self.edit(&random)
            let track = Self.track(&random)
            let map = StudioTimeMap(edit: edit, duration: Self.duration)
            let frames = StudioFrames(edit: edit, track: track, duration: Self.duration)
            let outputTime = random.between(0, map.outputDuration * 0.999)
            let time = map.source(at: outputTime)
            let shown = frames.framing.visible(at: time)
            // A target well inside the part shown, sized to it, so neither it nor the mark is cut off at the edge.
            // Picture content is whole pixels, so the target is centred on one and an odd number of pixels wide.
            let width = Double(frame.width), height = Double(frame.height)
            let target = NormalizedPoint(
                x: ((shown.x + random.between(0.2, 0.8) * shown.width) * width).rounded(.down) / width + 0.5 / width,
                y: ((shown.y + random.between(0.2, 0.8) * shown.height) * height).rounded(.down) / height + 0.5
                    / height)
            let side = 2 * max(2, (0.01 * shown.width * width).rounded()) + 1
            let radius = 0.04 * shown.width
            let ring = StillMark(
                shape: .circle(
                    NormalizedRect(
                        x: target.x - radius, y: target.y - radius * Double(frame.width) / Double(frame.height),
                        width: radius * 2, height: radius * 2 * Double(frame.width) / Double(frame.height))),
                color: Self.markColor, lineWidth: 0.003)
            // The mark is placed on recording time around, or away from, the moment shown.
            let start = random.chance(0.85) ? random.between(0, time) : random.between(time, Self.duration)
            let timed = TimedMark(
                mark: ring, start: start, end: random.chance(0.5) ? nil : start + random.between(0.1, 30))
            let mapped = map.mapped(
                RecordingAnnotations(
                    video: AnnotatedVideo(name: "recording.mp4", width: 1800, height: 1232), marks: [timed]))
            let marks = mapped.marks(from: outputTime, to: outputTime)
            let expectedShown = timed.start <= time && (timed.end ?? .infinity) > time
            #expect(
                !marks.isEmpty == expectedShown,
                "case \(index): the mark shows \(!marks.isEmpty) at output \(outputTime) s, recording \(time) s")
            guard expectedShown, !marks.isEmpty else { continue }
            shownCases += 1

            let expected = frames.framing.output(
                target, at: time, width: Double(Self.output.width), height: Double(Self.output.height))
            let reach = Double(Self.output.width) * 0.07
            let withTarget = try #require(
                StudioFrameRenderer.render(
                    try Self.painted(frame, at: target, side: side), at: time, marks: [],
                    frames: StudioFrames(framing: frames.framing, cursor: nil), size: Self.output))
            let withMark = try #require(
                StudioFrameRenderer.render(
                    frame, at: time, marks: marks, frames: StudioFrames(framing: frames.framing, cursor: nil),
                    size: Self.output))
            let markRGB = (r: UInt8(255), g: UInt8(0), b: UInt8(255))
            guard
                let content = try Self.centre(
                    of: Self.targetColor, in: withTarget.image, around: expected, reach: reach),
                let drawn = try Self.centre(of: markRGB, in: withMark.image, around: expected, reach: reach)
            else {
                Issue.record("case \(index): the target or the mark is not near \(expected) in the output")
                continue
            }
            let miss = hypot(drawn.x - content.x, drawn.y - content.y)
            worst = max(worst, miss)
            #expect(
                miss <= 1,
                "case \(index): the mark's centre \(drawn) is \(miss) px from its target's \(content), edit \(edit)")
        }
        print(
            "Zoom alignment: \(Self.cases) cases, seed \(String(Self.seed, radix: 16)), \(shownCases) with the mark shown, worst miss \(worst) px"
        )
        #expect(shownCases >= Self.cases / 2, "enough cases show the mark to measure it")
    }

    /// A random video frame and camera layout: maybe a background with random padding, corners and shape, maybe a
    /// camera as a bubble or a side panel of random size and corner, at a random export size.
    static func canvas(_ random: inout Generator) -> StudioCanvas {
        let style =
            random.chance(0.7)
            ? FrameStyle(
                background: FrameStyle.backgrounds[Int(random.next() % UInt64(FrameStyle.backgrounds.count))],
                padding: random.between(0, FrameStyle.paddings.upperBound), cornerRadius: random.between(0, 40),
                shadow: random.unit(), aspect: FrameStyle.aspects[Int(random.next() % 4)]) : nil
        let camera =
            random.chance(0.7)
            ? CameraLayout(
                placement: random.chance(0.5) ? .bubble : .side,
                shape: CameraLayout.Shape.allCases[Int(random.next() % 3)],
                size: random.between(CameraLayout.sizes.lowerBound, CameraLayout.sizes.upperBound),
                corner: CameraLayout.Corner.allCases[Int(random.next() % 4)]) : nil
        let resolutions: [ExportSettings.Resolution] = [.recording, .hd1080, .qhd1440, .uhd4K]
        return StudioCanvas(
            picture: PixelSize(width: 1800, height: 1232), style: style, camera: camera,
            resolution: resolutions[Int(random.next() % 4)])
    }

    /// Formal verification, property test. Rule: on any canvas (background, padding, corners, shape, a camera bubble
    /// or side panel, any export size up to 4K), a mark's centre is within 1 output pixel of the picture content it
    /// was placed on, at every zoom and crop. Each case varies the canvas, the edit and the moment as the zoom test
    /// does, and measures the painted target and the drawn mark on frames the export's scene draws.
    @Test func everyMarkStaysOnItsTargetOnAnyCanvas() async throws {
        let frame = try await Self.fixtureFrame()
        var random = Generator(state: Self.seed ^ 0xCA_4E5A)
        var worst = 0.0
        for index in 0..<60 {
            let canvas = Self.canvas(&random)
            let edit = Self.edit(&random)
            let map = StudioTimeMap(edit: edit, duration: Self.duration)
            let framing = StudioFraming(edit: edit, follow: nil)
            let frames = StudioFrames(framing: framing, cursor: nil)
            let outputTime = random.between(0, map.outputDuration * 0.999)
            let time = map.source(at: outputTime)
            let shown = framing.visible(at: time)
            let width = Double(frame.width), height = Double(frame.height)
            let target = NormalizedPoint(
                x: ((shown.x + random.between(0.25, 0.75) * shown.width) * width).rounded(.down) / width + 0.5 / width,
                y: ((shown.y + random.between(0.25, 0.75) * shown.height) * height).rounded(.down) / height + 0.5
                    / height)
            let side = 2 * max(3, (0.012 * shown.width * width).rounded()) + 1
            let radius = 0.04 * shown.width
            let ring = TimedMark(
                mark: StillMark(
                    shape: .circle(
                        NormalizedRect(
                            x: target.x - radius, y: target.y - radius * width / height, width: radius * 2,
                            height: radius * 2 * width / height)),
                    color: Self.markColor, lineWidth: 0.003),
                start: 0)
            let marks = map.mapped(
                RecordingAnnotations(
                    video: AnnotatedVideo(name: "recording.mp4", width: 1800, height: 1232), marks: [ring]))
            let scene = { (marks: RecordingAnnotations?) in
                StudioScene(
                    map: map, marks: marks, frames: frames, canvas: canvas, camera: nil, wallpaper: nil, frameRate: nil)
            }
            let inPicture = framing.output(
                target, at: time, width: canvas.picture.width, height: canvas.picture.height)
            let expected = CGPoint(x: canvas.picture.minX + inPicture.x, y: canvas.picture.minY + inPicture.y)
            let withTarget = try #require(
                scene(nil).render(screen: try Self.painted(frame, at: target, side: side), camera: nil, at: outputTime))
            let withMark = try #require(scene(marks).render(screen: frame, camera: nil, at: outputTime))
            let reach = canvas.picture.width * 0.07
            guard
                let content = try Self.centre(
                    of: Self.targetColor, in: withTarget.image, around: expected, reach: reach),
                let drawn = try Self.magentaCentre(in: withMark.image, around: expected, reach: reach)
            else {
                Issue.record("case \(index): the target or the mark is not near \(expected) on \(canvas.size)")
                continue
            }
            let miss = hypot(drawn.x - content.x, drawn.y - content.y)
            worst = max(worst, miss)
            #expect(miss <= 1, "case \(index): the mark is \(miss) px from its target on \(canvas)")
        }
        print("Canvas alignment: 60 cases, seed \(String(Self.seed ^ 0xCA_4E5A, radix: 16)), worst miss \(worst) px")
    }
}
