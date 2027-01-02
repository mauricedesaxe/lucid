import AVFoundation
import Foundation

/// Feeds one writer input as it asks, on its own queue, until the lane has nothing more, fails or is stopped.
class ExportLane: @unchecked Sendable {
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
final class VideoLane: ExportLane, @unchecked Sendable {
    let output: AVAssetReaderTrackOutput
    let adaptor: AVAssetWriterInputPixelBufferAdaptor
    let annotations: RecordingAnnotations?
    /// Which frames of sped-up sections to leave out; nil keeps every frame.
    var spedUp: SpedUpFrames?
    let end: Double
    let progress: @Sendable (Double) -> Void
    /// The frame kept last, written once the next kept one's time is known.
    var pending: CMSampleBuffer?
    /// The frame read last when it was left out, written after all when the next frame says so.
    var dropped: CMSampleBuffer?
    /// Copies of the last frame still to write: when each starts and the span whose marks it shows.
    var queued: [(sample: CMSampleBuffer, time: CMTime, from: Double, to: Double)] = []
    /// Set once the reader has no more frames.
    var readAll = false
    /// How the edit frames each output frame and draws the pointer; nil draws only the marks.
    var frames: StudioFrames?
    /// Where each output time plays in the recording.
    var map: StudioTimeMap?
    /// Frames a second drawn over a held frame while the output moves; nil when it does not.
    var motionRate: Int32?

    init(
        output: AVAssetReaderTrackOutput, input: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor,
        annotations: RecordingAnnotations?, spedUp: SpedUpFrames?, end: Double,
        progress: @escaping @Sendable (Double) -> Void
    ) {
        self.output = output
        self.adaptor = adaptor
        self.annotations = annotations
        self.spedUp = spedUp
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
            if let next {
                switch spedUp?.choose(next.presentationTimeStamp.seconds) ?? .keep {
                case .drop:
                    dropped = next
                    continue
                case .keepAfterPrevious:
                    if let frame = pending, let dropped {
                        queue(frame, until: dropped.presentationTimeStamp.seconds)
                        pending = dropped
                    }
                case .keep: break
                }
                dropped = nil
            } else if let frame = pending, let dropped, spedUp?.keepsLast(until: end) == true {
                queue(frame, until: dropped.presentationTimeStamp.seconds)
                pending = dropped
            }
            if let frame = pending {
                queue(frame, until: next?.presentationTimeStamp.seconds ?? end)
            }
            pending = next
            if next == nil { readAll = true }
        }
        return false
    }

    private func queue(_ sample: CMSampleBuffer, until: Double) {
        let size = sample.imageBuffer.map { (Double(CVPixelBufferGetWidth($0)), Double(CVPixelBufferGetHeight($0))) }
        let times = RecordingExporter.pieceTimes(
            of: sample.presentationTimeStamp, until: until, annotations: annotations, motionRate: motionRate
        ) { [frames, map] earlier, later in
            guard let frames, let size else { return true }
            let source = { (time: Double) in map?.source(at: time) ?? time }
            return frames.differ(source(earlier), source(later), width: size.0, height: size.1)
        }
        for (index, time) in times.enumerated() {
            let to = index + 1 < times.count ? times[index + 1].seconds : until
            queued.append((sample, time, time.seconds, to))
        }
    }

    private func write(_ piece: (sample: CMSampleBuffer, time: CMTime, from: Double, to: Double)) throws {
        guard let frame = piece.sample.imageBuffer else { return }
        let time = piece.time
        let rendered = try RecordingExporter.encodable(
            try RecordingExporter.render(
                frame, annotations: annotations, from: piece.from, to: piece.to, pool: adaptor.pixelBufferPool,
                frames: frames, map: map),
            pool: adaptor.pixelBufferPool)
        guard adaptor.append(rendered, withPresentationTime: time) else {
            throw RecordingExporter.Failure.writer("a frame was refused")
        }
        if end > 0 { progress(min(1, time.seconds / end)) }
    }
}

/// Copies one sound track's samples as they are.
final class AudioLane: ExportLane, @unchecked Sendable {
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
