import AVFoundation
import CoreVideo
import Foundation
import Testing

@testable import LucidKit

/// Rule: in a sped-up section the export keeps at most one frame for each slot of the output's frame grid, except
/// the last frame before and the first frame at or after a moment a mark starts or ends, which it always keeps;
/// every slot that holds a frame keeps one, and every frame played at normal speed is kept.
///
/// Bounded check on the real frame choice: every rate from 1.25 to 16 below, at 24, 30 and 60 frames a second,
/// with even frames and with uneven ones as a screen recording's are, through a speed-up alone, a speed-up to the
/// recording's end and a cut with two touching speed-ups, with no mark and with marks that start and end on a frame, between frames, inside
/// one slot and across a section's edge. The frames are passed in order to the same choice the export's video lane
/// makes.
struct SpedUpFramesTests {
    static let duration = 4.0
    static let rates = [1.25, 1.5, 2, 3, 4, 7.5, 16]
    static let frameRates = [24.0, 30, 60]

    /// The slot of the output's grid that `time` falls in, allowing a thousandth of a slot for the output clock's
    /// rounding.
    static func slot(_ time: Double, frameRate: Double) -> Double {
        (time * frameRate + 0.001).rounded(.down)
    }

    /// Recording times of the frames: every `1 / frameRate` seconds, or unevenly, with some frames missing and the
    /// rest a little early or late, never faster than the frame rate.
    static func sourceTimes(frameRate: Double, uneven: Bool) -> [Double] {
        let count = Int(duration * frameRate)
        return (0..<count).compactMap { index in
            let time = Double(index) / frameRate
            guard uneven else { return time }
            if index % 7 == 3 || index % 11 == 5 { return nil }
            return time + [0, 0.2, -0.15, 0.1][index % 4] / frameRate
        }
    }

    static func edits(rate: Double) -> [StudioEdit] {
        [
            StudioEdit(speeds: [SpeedSpan(span: TimeSpan(start: 1, end: 3), rate: rate)]),
            StudioEdit(speeds: [SpeedSpan(span: TimeSpan(start: 2, end: 4), rate: rate)]),
            StudioEdit(
                trimStart: 0.2, cuts: [TimeSpan(start: 0.5, end: 0.8)],
                speeds: [
                    SpeedSpan(span: TimeSpan(start: 1, end: 2), rate: rate),
                    SpeedSpan(span: TimeSpan(start: 2, end: 3), rate: SpeedSpan.maximumRate),
                ]),
        ]
    }

    /// Mark spans on recording time, each set checked on its own.
    static func markSets(frameRate: Double) -> [[(Double, Double?)]] {
        let frame = 1 / frameRate
        return [
            [],
            [(1 + 12 * frame, 2 + 30.5 * frame)],
            [(1.5, 1.5 + 0.3 * frame), (2.2 + 0.5 * frame, nil)],
            [(0.9, 1.1), (2.95, 3.4)],
            [(3.5, duration - 0.3 * frame)],
        ]
    }

    @Test func spedUpSectionsKeepOneFrameForEachSlot() throws {
        var cases = 0, frames = 0
        for frameRate in Self.frameRates {
            for uneven in [false, true] {
                let sources = Self.sourceTimes(frameRate: frameRate, uneven: uneven)
                for rate in Self.rates {
                    for edit in Self.edits(rate: rate) {
                        for markSet in Self.markSets(frameRate: frameRate) {
                            let box = StillMark(
                                shape: .box(NormalizedRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)),
                                color: RGBA(hex: 0xFF3B30))
                            let marks = RecordingAnnotations(
                                video: AnnotatedVideo(name: RecordingPackager.videoFile, width: 320, height: 180),
                                marks: markSet.map { TimedMark(mark: box, start: $0.0, end: $0.1) })
                            frames += try Self.check(
                                edit: edit, sources: sources, frameRate: frameRate, marks: marks,
                                label: "\(frameRate) fps, uneven \(uneven), \(rate)x, \(edit), marks \(markSet)")
                            cases += 1
                        }
                    }
                }
            }
        }
        print("checked \(cases) cases, \(frames) frames")
    }

    /// A frame the output plays, on the output clock as the composition rounds it, and whether it is sped up.
    typealias Frame = (time: Double, fast: Bool)

    /// Reads the frames at `sources` through `edit` as the export does and checks the rule; returns how many frames
    /// were read.
    static func check(
        edit: StudioEdit, sources: [Double], frameRate: Double, marks: RecordingAnnotations, label: String
    ) throws -> Int {
        let map = StudioTimeMap(edit: edit, duration: duration)
        let mapped = map.mapped(marks)
        var choice = try #require(SpedUpFrames(map: map, frameRate: frameRate, marks: mapped))
        let read = sources.compactMap { source -> Frame? in
            guard let output = map.output(at: source) else { return nil }
            let fast = edit.speeds.contains { $0.span.start <= source && source < $0.span.end }
            return ((output * 1e6).rounded() / 1e6, fast)
        }
        let kept = keptFrames(read, choice: &choice, end: map.outputDuration, label: label)
        let markTimes = mapped.marks.flatMap { [$0.start] + ($0.end.map { [$0] } ?? []) }
        let markAfter = { (index: Int) in
            markFollows(index, in: read, markTimes: markTimes, end: map.outputDuration)
        }
        expectNeededFramesKept(read, kept: kept, markAfter: markAfter, label: label)
        expectOneFramePerSlot(read, kept: kept, frameRate: frameRate, markAfter: markAfter, label: label)
        return read.count
    }

    /// Passes `read` in order to `choice` as the export's video lane does and returns which frames it writes.
    static func keptFrames(_ read: [Frame], choice: inout SpedUpFrames, end: Double, label: String) -> [Bool] {
        var kept: [Bool] = []
        for frame in read {
            switch choice.choose(frame.time) {
            case .drop: kept.append(false)
            case .keep: kept.append(true)
            case .keepAfterPrevious:
                #expect(kept.last == false, "a kept frame is kept again at \(frame.time) s, \(label)")
                kept[kept.count - 1] = true
                kept.append(true)
            }
        }
        if choice.keepsLast(until: end) {
            #expect(kept.last == false, "the last frame is kept again, \(label)")
            kept[kept.count - 1] = true
        }
        return kept
    }

    /// Whether a mark starts or ends after the frame at `index` and no later than the next frame, or before the
    /// output's end when it is the last.
    static func markFollows(_ index: Int, in read: [Frame], markTimes: [Double], end: Double) -> Bool {
        let next = index + 1 < read.count ? read[index + 1].time : nil
        return markTimes.contains { time in
            read[index].time < time && (next.map { time <= $0 } ?? (time < end))
        }
    }

    /// Every frame at normal speed is kept, and so are both frames on each side of a mark's start or end.
    static func expectNeededFramesKept(
        _ read: [Frame], kept: [Bool], markAfter: (Int) -> Bool, label: String
    ) {
        for (index, frame) in read.enumerated() {
            if !frame.fast {
                #expect(kept[index], "a frame at normal speed at \(frame.time) s is left out, \(label)")
            }
            if index > 0 && markAfter(index - 1) {
                #expect(
                    kept[index - 1] && kept[index],
                    "a frame next to a mark's start or end, \(frame.time) s, is left out, \(label)")
            }
        }
        if let last = read.indices.last, markAfter(last) {
            #expect(kept[last], "the last frame, before a mark's start or end, is left out, \(label)")
        }
    }

    /// Kept frames of a sped-up section share no slot unless the later one is next to a mark's start or end, and
    /// every slot a sped-up frame falls in keeps a frame.
    static func expectOneFramePerSlot(
        _ read: [Frame], kept: [Bool], frameRate: Double, markAfter: (Int) -> Bool, label: String
    ) {
        let keptIndices = read.indices.filter { kept[$0] }
        for (a, b) in zip(keptIndices, keptIndices.dropFirst()) where read[b].fast {
            #expect(
                markAfter(b - 1) || markAfter(b)
                    || slot(read[b].time, frameRate: frameRate) > slot(read[a].time, frameRate: frameRate),
                "frames at \(read[a].time) s and \(read[b].time) s share a slot, \(label)")
        }
        let fastSlots = Set(read.filter(\.fast).map { slot($0.time, frameRate: frameRate) })
        let keptSlots = Set(keptIndices.map { slot(read[$0].time, frameRate: frameRate) })
        #expect(fastSlots.isSubset(of: keptSlots), "a slot with a frame keeps none, \(label)")
    }

    // MARK: - A real export

    static let size = CaptureSize(width: 320, height: 180)
    /// The mask, over the plain right half of the clip.
    static let maskRect = NormalizedRect(x: 0.6, y: 0.2, width: 0.3, height: 0.6)

    /// A 4 s clip at 60 frames a second whose left half shows each frame's number in 8 bars, sped up 4x from 1 s to
    /// 2.5 s and from 3.5 s to the end. The output is 0–1 s at normal speed, 1–1.375 s fast, 1.375–2.375 s at normal
    /// speed and 2.375–2.5 s fast. One mask, from 1.6 s to 2.24 s, shows from 1.15 s to 1.31 s and ends in the middle
    /// of a slot whose other frames are left out; the other, from 3.7 s to 3.99 s, shows from 2.425 s to 2.4975 s
    /// and ends after the last frame.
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
        // 23 slots, the frames on both sides of the mask's start and end, and a frame cut where it ends.
        #expect((23...27).contains(count(1, 1.375)), "\(count(1, 1.375)) frames in the first fast part, not 90")
        // 8 slots, the frames next to the other mask's start and end, and frames cut where it starts and ends.
        #expect((8...12).contains(count(2.375, 3)), "\(count(2.375, 3)) frames in the last fast part, not 30")
        let shownSpans = masks.map { map.outputSpans(from: $0.start, to: $0.end ?? 4) }
        for (index, frame) in frames.enumerated() {
            let until = index + 1 < frames.count ? frames[index + 1].time : map.outputDuration
            let number = Self.number(in: frame.pixels)
            let shown = try #require(map.output(at: Double(number) / 60), "frame \(number) is not in the edit")
            // The picture is the newest one the recording had by then, or one from less than a slot before it.
            #expect(
                shown <= frame.time + 1e-3 && frame.time - shown < 1.0 / 60 + 1e-3,
                "frame at \(frame.time) s shows recording frame \(number), from \(shown) s")
            let masked = RedactionCoverageTests.uncoveredPixels(Self.maskRect, in: frame.pixels) == 0
            // A frame is masked when the middle of its time is. The export's clock ticks 600 times a second and may
            // move a cut by half a tick, so a frame whose middle is within a tick of a mask's edge is left to the
            // check below.
            let tick = 1.0 / 600, middle = (frame.time + until) / 2
            let spans = shownSpans.joined()
            if !spans.contains(where: { abs(middle - $0.start) < tick || abs(middle - $0.end) < tick }) {
                #expect(masked == spans.contains { $0.start <= middle && middle < $0.end }, "mask at \(frame.time) s")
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
