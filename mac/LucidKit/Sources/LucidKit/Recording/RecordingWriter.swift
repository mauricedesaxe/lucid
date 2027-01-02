import AVFoundation
import CoreMedia
import CoreVideo

/// What one recording captured and wrote.
public struct FrameCounts: Codable, Sendable, Equatable {
    /// Video frames, of the screen or the camera, captured between the start and the stop,
    /// pauses left out.
    public var captured = 0
    /// Captured frames handed to the file. When the writer stopped early, the file keeps those
    /// that reached the disk: its whole fragments, or what of the first one did.
    public var written = 0
    /// Captured frames the encoder was not ready for.
    public var dropped = 0
}

/// The media tracks a recording captures: ScreenCaptureKit's screen and system audio, and the
/// microphone from ScreenCaptureKit or, for a camera-only recording, AVFoundation.
public enum MediaTrack: String, Codable, Sendable, CaseIterable {
    case screen
    case systemAudio
    case microphone
}

/// Writes video frames, of the screen or the camera, and audio to an MP4 on one timeline.
///
/// While recording, the file is a fragmented MP4 that gains a fragment every
/// `fragmentInterval`, so when the writer fails, as on a full disk, or Lucid quits, the file still
/// opens and plays what reached the disk: its whole fragments, or what of the first one did. Finishing turns it into an ordinary MP4;
/// `RecordingPackager` then moves its index to the front for fast start.
///
/// Confined to the serial queue that feeds it: every call after `init` comes from that queue.
public final class RecordingWriter: @unchecked Sendable {
    public struct Options: Codable, Sendable, Equatable {
        public var size: CaptureSize
        public var frameRate: Int
        public var systemAudio: Bool
        public var microphone: Bool

        public init(size: CaptureSize, frameRate: Int, systemAudio: Bool, microphone: Bool) {
            self.size = size
            self.frameRate = frameRate
            self.systemAudio = systemAudio
            self.microphone = microphone
        }
    }

    /// What `finish` hands back for packaging.
    public struct Result: Sendable {
        public var duration: CMTime
        public var counts: FrameCounts
        public var timeline: RecordingTimeline
        public var audioTracks: [MediaTrack]
        public var sources: [(host: CMTime, rect: CGRect)]
        /// Why the writer stopped before the end, when it did. The file then holds what reached
        /// the disk, its whole fragments or what of the first one did, which can be shorter than
        /// `duration`.
        public var failure: Failure?
    }

    public enum Failure: Error, Equatable, LocalizedError {
        case notStarted
        case writer(String)

        public var errorDescription: String? {
            switch self {
            case .notStarted: "The recording never started."
            case .writer(let reason): "Lucid could not write the video: \(reason)"
            }
        }
    }

    /// How much recording a crash or a failed write can lose at most, besides what the encoder
    /// still holds.
    public static let fragmentInterval = CMTime(value: 1, timescale: 1)

    public let url: URL
    public let options: Options
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audio: [MediaTrack: AVAssetWriterInput]

    public private(set) var timeline: RecordingTimeline?
    public private(set) var counts = FrameCounts()
    private var lastFrame: CVPixelBuffer?
    private var lastVideoTime = CMTime.negativeInfinity
    /// Where each audio track's next sample goes, counted in samples from recording time zero.
    /// The AAC encoder packs what it is given end to end, so the writer fills every gap with
    /// silence and trims every overlap to keep sound where the clock says it belongs.
    private var nextAudioSample: [MediaTrack: Int64] = [:]
    private var audioWritten: Set<MediaTrack> = []
    private var sources: [(host: CMTime, rect: CGRect)] = []

    public init(url: URL, options: Options) throws {
        self.url = url
        self.options = options
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.movieFragmentInterval = Self.fragmentInterval

        let pixels = Double(options.size.width * options.size.height)
        video = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: options.size.width,
                AVVideoHeightKey: options.size.height,
                AVVideoColorPropertiesKey: [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
                ],
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: Int(pixels * Double(options.frameRate) * 0.08),
                    AVVideoExpectedSourceFrameRateKey: options.frameRate,
                    AVVideoMaxKeyFrameIntervalKey: options.frameRate * 2,
                    // Reordered frames make the fragmented writer fail partway through a live capture
                    // (-16341, an invalid sample time), so frames are stored in the order they are shown.
                    AVVideoAllowFrameReorderingKey: false,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                ],
            ])
        video.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        writer.add(video)

        var audio: [MediaTrack: AVAssetWriterInput] = [:]
        for (track, on, channels) in [
            (MediaTrack.systemAudio, options.systemAudio, 2), (.microphone, options.microphone, 1),
        ]
        where on {
            let input = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: channels,
                    AVEncoderBitRateKey: channels == 2 ? 192_000 : 96_000,
                ])
            input.expectsMediaDataInRealTime = true
            writer.add(input)
            audio[track] = input
        }
        self.audio = audio
    }

    /// Starts recording time at a host time. The latest frame seen so far opens the video, so a
    /// still screen is not black until it next changes.
    public func begin(at host: CMTime) throws {
        guard writer.startWriting() else { throw Failure.writer(writer.error?.localizedDescription ?? "cannot start") }
        writer.startSession(atSourceTime: .zero)
        timeline = RecordingTimeline(start: host)
        if let lastFrame { write(lastFrame, at: .zero, captured: false) }
    }

    public func pause(at host: CMTime) {
        timeline?.pause(at: host)
    }

    public func resume(at host: CMTime) {
        timeline?.resume(at: host)
    }

    /// Where the recorded picture sits on screen, in global points; kept when it changes.
    public func noteSource(_ rect: CGRect, at host: CMTime) {
        if sources.last?.rect != rect { sources.append((host, rect)) }
    }

    public func appendFrame(_ frame: CVPixelBuffer, at host: CMTime) {
        lastFrame = frame
        guard let time = timeline?.recordingTime(at: host) else { return }
        counts.captured += 1
        guard time > lastVideoTime else { return }
        write(frame, at: time, captured: true)
    }

    public func appendAudio(_ sample: CMSampleBuffer, to track: MediaTrack) {
        guard let input = audio[track], let timeline,
            let format = sample.formatDescription, let rate = format.audioStreamBasicDescription?.mSampleRate,
            let time = timeline.recordingTime(at: sample.presentationTimeStamp)
        else { return }
        let scale = CMTimeScale(rate)
        let first = Int64((time.seconds * rate).rounded())
        let next = nextAudioSample[track] ?? 0
        var sample = sample
        var start = first
        if first < next {
            // Overlaps what is already written, as a buffer straddling a pause does.
            let overlap = Int(next - first)
            guard overlap < sample.numSamples,
                let rest = try? CMSampleBuffer(copying: sample, forRange: overlap..<sample.numSamples)
            else { return }
            sample = rest
            start = next
        }
        var position = next
        while position < start {
            let frames = Int(min(start - position, 4_096))
            guard
                let silence = Self.silence(like: format, frames: frames, at: CMTime(value: position, timescale: scale)),
                input.isReadyForMoreMediaData, input.append(silence)
            else { return }
            position += Int64(frames)
            nextAudioSample[track] = position
        }
        let shift = CMTime(value: start, timescale: scale) - sample.presentationTimeStamp
        guard input.isReadyForMoreMediaData,
            let timings = try? sample.sampleTimingInfos().map({ timing in
                CMSampleTimingInfo(
                    duration: timing.duration, presentationTimeStamp: timing.presentationTimeStamp + shift,
                    decodeTimeStamp: .invalid)
            }),
            let retimed = try? CMSampleBuffer(copying: sample, withNewTiming: timings),
            input.append(retimed)
        else { return }
        audioWritten.insert(track)
        nextAudioSample[track] = start + Int64(sample.numSamples)
    }

    /// Silent linear PCM in the same format as the track's own buffers.
    static func silence(like format: CMFormatDescription, frames: Int, at time: CMTime) -> CMSampleBuffer? {
        guard let description = format.audioStreamBasicDescription else { return nil }
        let planes =
            description.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
            ? Int(description.mChannelsPerFrame) : 1
        let bytes = frames * Int(description.mBytesPerFrame) * planes
        var block: CMBlockBuffer?
        guard
            CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil,
                offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
                == noErr,
            let block,
            CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
                == noErr
        else { return nil }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: frames,
            presentationTimeStamp: time, packetDescriptions: nil, sampleBufferOut: &sample)
        return sample
    }

    /// The writer's error once it failed, so the recorder can stop early.
    public var failure: Failure? {
        writer.status == .failed ? .writer(writer.error?.localizedDescription ?? "unknown") : nil
    }

    /// Ends recording time at a host time, holds the last frame until then and finishes the file.
    /// Once recording has begun it always hands back a result; a writer that failed, before or
    /// while finishing, leaves the fragments already on disk and names why in `failure`.
    public func finish(at host: CMTime, completion: @escaping @Sendable (Swift.Result<Result, Failure>) -> Void) {
        guard let timeline else { return completion(.failure(.notStarted)) }
        let end = timeline.elapsed(at: host)
        var result = Result(
            duration: end, counts: counts, timeline: timeline,
            audioTracks: MediaTrack.allCases.filter(audioWritten.contains), sources: sources)
        if let failure {
            result.failure = failure
            Self.dropIncompleteFragments(url)
            return completion(.success(result))
        }
        if let lastFrame, end > lastVideoTime { write(lastFrame, at: end, captured: false) }
        video.markAsFinished()
        audio.values.forEach { $0.markAsFinished() }
        writer.endSession(atSourceTime: end)
        writer.finishWriting { [self, result] in
            var finished = result
            if writer.status != .completed {
                finished.failure = .writer(writer.error?.localizedDescription ?? "did not finish")
                Self.dropIncompleteFragments(url)
            }
            completion(.success(finished))
        }
    }

    /// Cuts a file the writer stopped writing early back to what reached the disk.
    ///
    /// When the disk fills partway through a fragment's samples, AVFoundation still writes that
    /// fragment's index where the samples stopped reaching the disk, at the start of a disk block.
    /// The index then lists samples the file does not hold, and every export of the file fails
    /// with -11880 (Invalid sample cursor), so audio.m4a and the fast-start copy cannot be made.
    /// Cutting the file before that index keeps what the writer keeps when the disk fills between
    /// fragments: every whole fragment. When the index is the first fragment's movie header, which
    /// the file cannot play without, it is rewritten in its place to list only the samples on disk.
    /// A file whose fragments are all whole is left as it is.
    public static func dropIncompleteFragments(_ url: URL) {
        guard let cut = try? MP4Boxes.incompleteFragmentCut(in: url), let handle = try? FileHandle(forUpdating: url)
        else { return }
        defer { try? handle.close() }
        do {
            let length = try handle.seekToEnd()
            try handle.seek(toOffset: cut.offset)
            let replaced = try handle.read(upToCount: cut.index.count) ?? Data()
            do {
                try handle.seek(toOffset: cut.offset)
                try handle.write(contentsOf: cut.index)
            } catch {
                // The disk refused the new header, perhaps partway: the file goes back to how it was.
                try handle.seek(toOffset: cut.offset)
                try handle.write(contentsOf: replaced)
                try handle.truncate(atOffset: length)
                return
            }
            try handle.truncate(atOffset: cut.offset + UInt64(cut.index.count))
        } catch {
            // The disk refused a read, the restore or the cut; nothing more can be done for the
            // file here, so the caller goes on with it as it is.
        }
    }

    private func write(_ frame: CVPixelBuffer, at time: CMTime, captured: Bool) {
        guard video.isReadyForMoreMediaData else {
            if captured { counts.dropped += 1 }
            return
        }
        guard adaptor.append(frame, withPresentationTime: time) else { return }
        lastVideoTime = time
        if captured { counts.written += 1 }
    }
}
