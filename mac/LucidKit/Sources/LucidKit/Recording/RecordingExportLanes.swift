import AVFoundation
import Foundation
import os

/// When an export last wrote a frame or a sound sample, so it can tell a stalled export from a slow one.
final class ExportWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var last = ContinuousClock.now

    func wrote() { lock.withLock { last = .now } }

    var idle: Duration { lock.withLock { .now - last } }

    /// Throws `stalled` once nothing has been written for `limit`, after ending every lane still running, or
    /// returns when cancelled. A stalled lane cannot end on its queue, as a read that never returns holds it.
    func stop(_ lanes: [ExportLane], after limit: Duration) async throws {
        while !Task.isCancelled {
            if idle >= limit {
                for lane in lanes { lane.end(RecordingExporter.Failure.stalled) }
                throw RecordingExporter.Failure.stalled
            }
            try? await Task.sleep(for: min(limit / 4, .seconds(1)))
        }
    }
}

/// Feeds one writer input as it asks, on its own queue, until the lane has nothing more, fails or is stopped.
class ExportLane: @unchecked Sendable {
    let input: AVAssetWriterInput
    let queue: DispatchQueue
    let watch: ExportWatch
    private let lock = NSLock()
    /// Set once the lane has ended; touched only under `lock`, like `continuation`.
    private var finished = false
    private var continuation: CheckedContinuation<Void, any Error>?
    /// Set from any thread when the lane's task is cancelled, so a `fill` already running stops between samples
    /// instead of writing on until the input stops asking.
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    var isCancelled: Bool { cancelled.withLock { $0 } }

    init(input: AVAssetWriterInput, label: String, watch: ExportWatch) {
        self.input = input
        self.watch = watch
        queue = DispatchQueue(label: "io.github.mauricedesaxe.Lucid.export.\(label)")
    }

    /// Whether the lane has ended; a read that returns after the export was stopped then writes nothing.
    var ended: Bool { lock.withLock { finished } }

    /// Writes what the input takes now; true once there is nothing more to write.
    func fill() throws -> Bool { true }

    /// Returns when the lane has written everything, throws when it fails, and stops when its task is cancelled,
    /// as the export's other lanes are when one fails.
    func pump() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                queue.async { [self] in
                    let waits = lock.withLock {
                        if !finished { self.continuation = continuation }
                        return !finished
                    }
                    guard waits else { return continuation.resume(throwing: CancellationError()) }
                    input.requestMediaDataWhenReady(on: queue) { [self] in
                        guard !ended else { return }
                        do {
                            if try fill() { end(nil) }
                        } catch {
                            end(error)
                        }
                    }
                }
            }
        } onCancel: {
            // Ended here, not on `queue`, which a read that never returns may hold; the export settles the queue
            // before it cancels the writer.
            cancelled.withLock { $0 = true }
            end(CancellationError())
        }
    }

    /// Returns once `queue` has finished the sample it is on, so the writer can be cancelled without a sample still
    /// going in, or after `limit` when a read that never returns holds the queue.
    func settle(within limit: Duration) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let pending = OSAllocatedUnfairLock(initialState: true)
            let resume: @Sendable () -> Void = {
                let first = pending.withLock { was in
                    defer { was = false }
                    return was
                }
                if first { done.resume() }
            }
            queue.async(execute: resume)
            DispatchQueue.global().asyncAfter(deadline: .now() + limit.timeInterval, execute: resume)
        }
    }

    /// Ends the lane once: on `queue` when it is done, or from anywhere when it failed or is stopped, when the
    /// writer is cancelled next and the input need not be finished.
    func end(_ error: (any Error)?) {
        let waiting: CheckedContinuation<Void, any Error>?? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            defer { continuation = nil }
            return .some(continuation)
        }
        guard let waiting else { return }
        if let error {
            waiting?.resume(throwing: error)
        } else {
            input.markAsFinished()
            waiting?.resume()
        }
    }
}

/// Copies one reader output's samples to its writer input as they are, telling `progress` how far they reach.
final class AudioLane: ExportLane, @unchecked Sendable {
    let output: AVAssetReaderOutput
    /// Reads the next sample from `output`.
    let read: RecordingExporter.SoundRead
    var progress: (@Sendable (Double) -> Void)?
    /// Seconds the output lasts, for `progress`.
    var end = 0.0

    init(
        output: AVAssetReaderOutput, input: AVAssetWriterInput, label: String, watch: ExportWatch,
        read: @escaping RecordingExporter.SoundRead = { $0.copyNextSampleBuffer() }
    ) {
        self.output = output
        self.read = read
        super.init(input: input, label: label, watch: watch)
    }

    override func fill() throws -> Bool {
        while input.isReadyForMoreMediaData, !isCancelled {
            guard let sample = read(output) else { return true }
            if ended { return false }
            guard input.append(sample) else {
                throw RecordingExporter.Failure.writer(
                    input.mediaType == .video ? "a frame was refused" : "a sound sample was refused")
            }
            watch.wrote()
            if let progress, end > 0 { progress(min(1, sample.presentationTimeStamp.seconds / end)) }
        }
        return false
    }
}

extension Duration {
    /// The duration in seconds, for Dispatch.
    var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}
