import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation

/// Writes `export.mp4`, the recording meant for sharing: every frame of recording.mp4 with the masks shown at its
/// time burned in first and the other marks drawn over them, and the sound copied as it is. recording.mp4 stays
/// the untouched original on this Mac.
public enum RecordingExporter {
    public static let exportFile = "export.mp4"
    /// Where the export is written until it is complete, so a failed or stopped export leaves no export.mp4.
    static let partialFile = "export.partial.mp4"

    public enum Failure: Error, Equatable, LocalizedError {
        case marksUnreadable(String)
        case noVideo
        case cannotDraw
        case reader(String)
        case writer(String)

        public var errorDescription: String? {
            switch self {
            case .marksUnreadable(let reason): "Lucid cannot read this recording's marks, so it will not export it: \(reason)"
            case .noVideo: "The recording has no video to export."
            case .cannotDraw: "Lucid could not draw the marks on a frame, so it stopped the export."
            case .reader(let reason): "Lucid could not read the recording: \(reason)"
            case .writer(let reason): "Lucid could not write export.mp4: \(reason)"
            }
        }
    }

    /// The marks saved in `folder`, or nil when it has no annotations.json; throws when the file cannot be read.
    static func marks(in folder: URL) throws -> RecordingAnnotations? {
        do {
            return try RecordingAnnotations.read(in: folder)
        } catch {
            throw Failure.marksUnreadable(error.localizedDescription)
        }
    }

    /// Exports the recording in `folder` to `export.mp4` beside it and returns its URL. `progress` hears the share
    /// of the recording written so far, from 0 to 1, from a background queue.
    @discardableResult
    public static func export(folder: URL, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        let annotations = try marks(in: folder)
        let partial = folder.appending(path: partialFile)
        let output = folder.appending(path: exportFile)
        try? FileManager.default.removeItem(at: partial)
        do {
            try await ExportJob(
                source: folder.appending(path: RecordingPackager.videoFile), destination: partial,
                annotations: annotations, progress: progress
            ).run()
            try? FileManager.default.removeItem(at: output)
            try FileManager.default.moveItem(at: partial, to: output)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
        return output
    }

    /// Removes an export made before the marks changed, so no file meant for sharing misses a newer mask.
    public static func removeExport(in folder: URL) {
        try? FileManager.default.removeItem(at: folder.appending(path: exportFile))
    }

    /// When each exported copy of a source frame starts: the frame's own time, then every mark start or end
    /// that falls while it is on screen, so a mark shows only from its start to its end even on a frame held
    /// for seconds. Each copy takes the marks of its rounded times, so a start is rounded down and an end up: a
    /// mark whose end falls between two ticks would otherwise stay on the copy cut at its end, held for seconds.
    static func pieceTimes(of start: CMTime, until: Double, annotations: RecordingAnnotations?) -> [CMTime] {
        var times = [start]
        guard let annotations else { return times }
        let scale = max(start.timescale, 600)
        let starts = annotations.marks.map { tick($0.start, scale: scale, up: false) }
        let ends = annotations.marks.compactMap { $0.end.map { tick($0, scale: scale, up: true) } }
        for time in Set(starts + ends).sorted() where time > start && time.seconds < until {
            times.append(time)
        }
        return times
    }

    /// `seconds` on a `scale` grid, rounded down or up as the time comparisons of the marks see it.
    private static func tick(_ seconds: Double, scale: CMTimeScale, up: Bool) -> CMTime {
        var value = CMTimeValue((seconds * Double(scale)).rounded())
        while up ? Double(value) / Double(scale) < seconds : Double(value) / Double(scale) > seconds { value += up ? 1 : -1 }
        return CMTime(value: value, timescale: scale)
    }

    /// One video frame with the marks shown during `[from, to)` burned in; the frame as it is when none show.
    static func render(_ frame: CVPixelBuffer, annotations: RecordingAnnotations?, from: Double, to: Double, pool: CVPixelBufferPool?) throws
        -> CVPixelBuffer
    {
        let marks = annotations?.marks(from: from, to: to) ?? []
        guard !marks.isEmpty else { return frame }
        guard let image = cgImage(frame), let redacted = StillMarkRenderer.burn(marks, into: image),
            let pool, let out = draw(redacted.image, pool: pool)
        else { throw Failure.cannotDraw }
        return out
    }

    /// Copies a 32BGRA frame's pixels into an sRGB image.
    static func cgImage(_ frame: CVPixelBuffer) -> CGImage? {
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_32BGRA,
            let context = CGContext(
                data: CVPixelBufferGetBaseAddress(frame), width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame),
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(frame), space: StillRenderer.colorSpace,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { return nil }
        return context.makeImage()
    }

    /// A new 32BGRA frame from `pool` holding `image`.
    static func draw(_ image: CGImage, pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: StillRenderer.colorSpace,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)))
        return buffer
    }
}

/// One export: reads recording.mp4, renders each frame once the next frame's time says how long it shows, and
/// writes the frames and the untouched sound to a fast-start MP4.
private final class ExportJob: @unchecked Sendable {
    let source: URL
    let destination: URL
    let annotations: RecordingAnnotations?
    let progress: @Sendable (Double) -> Void

    init(source: URL, destination: URL, annotations: RecordingAnnotations?, progress: @escaping @Sendable (Double) -> Void) {
        self.source = source
        self.destination = destination
        self.annotations = annotations
        self.progress = progress
    }

    func run() async throws {
        typealias Failure = RecordingExporter.Failure
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.noVideo }
        let (size, frameRate, range) = try await track.load(.naturalSize, .nominalFrameRate, .timeRange)
        let duration = try await asset.load(.duration)
        let end = max(range.end, duration).seconds
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw Failure.reader(error.localizedDescription) }
        let videoOut = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        videoOut.alwaysCopiesSampleData = false
        reader.add(videoOut)

        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: destination, fileType: .mp4) } catch { throw Failure.writer(error.localizedDescription) }
        writer.shouldOptimizeForNetworkUse = true
        let width = Int(size.width), height = Int(size.height)
        let fps = max(1, Int(frameRate.rounded()))
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(Double(width * height) * Double(fps) * 0.08),
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(videoIn)

        var audio: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        for audioTrack in audioTracks {
            let out = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            reader.add(out)
            let hint = try await audioTrack.load(.formatDescriptions).first
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
            writer.add(input)
            audio.append((out, input))
        }

        guard reader.startReading() else { throw Failure.reader(reader.error?.localizedDescription ?? "cannot start") }
        guard writer.startWriting() else { throw Failure.writer(writer.error?.localizedDescription ?? "cannot start") }
        writer.startSession(atSourceTime: .zero)

        let video = VideoLane(output: videoOut, input: videoIn, adaptor: adaptor, annotations: annotations, end: end, progress: progress)
        let sounds = audio.enumerated().map { index, lane in AudioLane(output: lane.0, input: lane.1, label: "audio\(index)") }
        do {
            // When one lane fails, the group stops the others and waits for them before the writer is cancelled.
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await video.pump() }
                for sound in sounds {
                    group.addTask { try await sound.pump() }
                }
                try await group.waitForAll()
            }
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }
        if reader.status == .failed { throw Failure.reader(reader.error?.localizedDescription ?? "unknown") }
        writer.endSession(atSourceTime: CMTime(seconds: end, preferredTimescale: 600))
        // Not `await writer.finishWriting()`: the completion thunk Swift makes for it replaces the one
        // AVAssetExportSession's async export resumes through, and that export then crashes when it finishes.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            writer.finishWriting { done.resume() }
        }
        guard writer.status == .completed else { throw Failure.writer(writer.error?.localizedDescription ?? "did not finish") }
        progress(1)
    }
}

/// Feeds one writer input as it asks, on its own queue, until the lane has nothing more, fails or is stopped.
private class ExportLane: @unchecked Sendable {
    let input: AVAssetWriterInput
    let queue: DispatchQueue
    /// Set once the lane has ended; touched only on `queue`, like `continuation`.
    private var finished = false
    private var continuation: CheckedContinuation<Void, any Error>?

    init(input: AVAssetWriterInput, label: String) {
        self.input = input
        queue = DispatchQueue(label: "io.github.mauricedesaxe.Lucid.export.\(label)")
    }

    /// Writes what the input takes now; true once there is nothing more to write.
    func fill() throws -> Bool { true }

    /// Returns when the lane has written everything, throws when it fails, and stops when its task is cancelled,
    /// as the export's other lanes are when one fails.
    func pump() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                queue.async { [self] in
                    guard !finished else { return continuation.resume(throwing: CancellationError()) }
                    self.continuation = continuation
                    input.requestMediaDataWhenReady(on: queue) { [self] in
                        guard !finished else { return }
                        do {
                            if try fill() { end(nil) }
                        } catch {
                            end(error)
                        }
                    }
                }
            }
        } onCancel: {
            queue.async { [self] in end(CancellationError()) }
        }
    }

    /// Ends the lane once; on `queue`.
    private func end(_ error: (any Error)?) {
        guard !finished else { return }
        finished = true
        input.markAsFinished()
        if let error { continuation?.resume(throwing: error) } else { continuation?.resume() }
        continuation = nil
    }
}

/// Feeds rendered frames to the writer as it asks for them.
private final class VideoLane: ExportLane, @unchecked Sendable {
    let output: AVAssetReaderTrackOutput
    let adaptor: AVAssetWriterInputPixelBufferAdaptor
    let annotations: RecordingAnnotations?
    let end: Double
    let progress: @Sendable (Double) -> Void
    /// The frame read last, written once the next one's time is known.
    var pending: CMSampleBuffer?
    /// Copies of the last frame still to write: when each starts and the span whose marks it shows.
    var queued: [(sample: CMSampleBuffer, time: CMTime, from: Double, to: Double)] = []
    /// Set once the reader has no more frames.
    var readAll = false

    init(
        output: AVAssetReaderTrackOutput, input: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor,
        annotations: RecordingAnnotations?, end: Double, progress: @escaping @Sendable (Double) -> Void
    ) {
        self.output = output
        self.adaptor = adaptor
        self.annotations = annotations
        self.end = end
        self.progress = progress
        super.init(input: input, label: "video")
    }

    override func fill() throws -> Bool {
        while input.isReadyForMoreMediaData {
            if !queued.isEmpty {
                try write(queued.removeFirst())
                continue
            }
            if readAll { return true }
            let next = output.copyNextSampleBuffer()
            if let frame = pending {
                queue(frame, until: next?.presentationTimeStamp.seconds ?? end)
            }
            pending = next
            if next == nil { readAll = true }
        }
        return false
    }

    private func queue(_ sample: CMSampleBuffer, until: Double) {
        let times = RecordingExporter.pieceTimes(of: sample.presentationTimeStamp, until: until, annotations: annotations)
        for (index, time) in times.enumerated() {
            let to = index + 1 < times.count ? times[index + 1].seconds : until
            queued.append((sample, time, time.seconds, to))
        }
    }

    private func write(_ piece: (sample: CMSampleBuffer, time: CMTime, from: Double, to: Double)) throws {
        guard let frame = piece.sample.imageBuffer else { return }
        let time = piece.time
        let rendered = try RecordingExporter.render(
            frame, annotations: annotations, from: piece.from, to: piece.to, pool: adaptor.pixelBufferPool)
        guard adaptor.append(rendered, withPresentationTime: time) else {
            throw RecordingExporter.Failure.writer("a frame was refused")
        }
        if end > 0 { progress(min(1, time.seconds / end)) }
    }
}

/// Copies one sound track's samples as they are.
private final class AudioLane: ExportLane, @unchecked Sendable {
    let output: AVAssetReaderTrackOutput

    init(output: AVAssetReaderTrackOutput, input: AVAssetWriterInput, label: String) {
        self.output = output
        super.init(input: input, label: label)
    }

    override func fill() throws -> Bool {
        while input.isReadyForMoreMediaData {
            guard let sample = output.copyNextSampleBuffer() else { return true }
            guard input.append(sample) else { throw RecordingExporter.Failure.writer("a sound sample was refused") }
        }
        return false
    }
}
