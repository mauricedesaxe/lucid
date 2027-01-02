import AVFoundation
import Foundation

/// An export drawn frame by frame through a studio scene: every frame on a fixed grid of `frameRate` frames a
/// second, at the canvas's size, with the camera in its place, and the sound of every track mixed into one,
/// sped-up speech keeping its pitch. Written as a fast-start MP4.
final class RenditionJob: @unchecked Sendable {
    let screen: AVAsset
    let camera: AVAsset?
    let scene: StudioScene
    let frameRate: Int
    let destination: URL
    let stallLimit: Duration
    let readSound: RecordingExporter.SoundRead
    let progress: @Sendable (Double) -> Void

    init(
        screen: AVAsset, camera: AVAsset?, scene: StudioScene, frameRate: Int, destination: URL,
        stallLimit: Duration = RecordingExporter.stallLimit,
        readSound: @escaping RecordingExporter.SoundRead = { $0.copyNextSampleBuffer() },
        progress: @escaping @Sendable (Double) -> Void
    ) {
        self.screen = screen
        self.camera = camera
        self.scene = scene
        self.frameRate = frameRate
        self.destination = destination
        self.stallLimit = stallLimit
        self.readSound = readSound
        self.progress = progress
    }

    func run() async throws {
        typealias Failure = RecordingExporter.Failure
        let rendition = try await StudioRendition.make(
            screen: screen, camera: camera, scene: scene, frameRate: frameRate)
        let composition = rendition.composition
        let end = scene.map.outputDuration
        let videoTracks = try await composition.loadTracks(withMediaType: .video)
        let audioTracks = try await composition.loadTracks(withMediaType: .audio)
        try Task.checkCancellation()

        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: composition) } catch { throw Failure.reader(error.localizedDescription) }
        reader.timeRange = CMTimeRange(start: .zero, duration: StudioComposition.time(end))
        let videoOut = AVAssetReaderVideoCompositionOutput(
            videoTracks: videoTracks,
            videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        videoOut.videoComposition = rendition.video
        videoOut.alwaysCopiesSampleData = false
        reader.add(videoOut)

        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: destination, fileType: .mp4) } catch {
            throw Failure.writer(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = true
        let size = scene.canvas.size
        let videoIn = Self.videoInput(width: size.width, height: size.height, fps: frameRate)
        videoIn.expectsMediaDataInRealTime = false
        writer.add(videoIn)

        var sound: (AVAssetReaderAudioMixOutput, AVAssetWriterInput)?
        if !audioTracks.isEmpty {
            let out = AVAssetReaderAudioMixOutput(
                audioTracks: audioTracks,
                audioSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                ])
            // Sped-up speech keeps its pitch.
            out.audioTimePitchAlgorithm = .spectral
            reader.add(out)
            let input = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 192_000,
                ])
            writer.add(input)
            sound = (out, input)
        }

        guard reader.startReading() else { throw Failure.reader(reader.error?.localizedDescription ?? "cannot start") }
        guard writer.startWriting() else { throw Failure.writer(writer.error?.localizedDescription ?? "cannot start") }
        writer.startSession(atSourceTime: .zero)

        let watch = ExportWatch()
        let video = AudioLane(output: videoOut, input: videoIn, label: "video", watch: watch)
        video.progress = progress
        video.end = end
        let audio = sound.map { AudioLane(output: $0.0, input: $0.1, label: "audio", watch: watch, read: readSound) }
        try await write([video] + (audio.map { [$0] } ?? []), watch: watch, reader: reader, writer: writer)
        if reader.status == .failed { throw Failure.reader(reader.error?.localizedDescription ?? "unknown") }
        writer.endSession(atSourceTime: StudioComposition.time(end))
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            writer.finishWriting { done.resume() }
        }
        guard writer.status == .completed else {
            throw Failure.writer(writer.error?.localizedDescription ?? "did not finish")
        }
        progress(1)
    }

    /// Pumps every lane to the end. When one fails, the export is cancelled or nothing is written for
    /// `stallLimit`, every lane stops and the reader and writer are cancelled.
    private func write(
        _ lanes: [ExportLane], watch: ExportWatch, reader: AVAssetReader, writer: AVAssetWriter
    ) async throws {
        let stallLimit = stallLimit
        do {
            // When one lane fails or the export is cancelled, the group stops the others first. A stall ends every
            // lane at once instead, without waiting for the queue a stuck read holds.
            try await withThrowingTaskGroup(of: Void.self) { group in
                for lane in lanes {
                    group.addTask { try await lane.pump() }
                }
                group.addTask { try await watch.stop(lanes, after: stallLimit) }
                for _ in lanes {
                    try await group.next()
                }
                group.cancelAll()
            }
            try Task.checkCancellation()
        } catch {
            for lane in lanes { await lane.settle(within: .seconds(1)) }
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }
    }

    /// An H.264 input of this size and frame rate, tagged as Rec. 709.
    static func videoInput(width: Int, height: Int, fps: Int) -> AVAssetWriterInput {
        AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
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
    }
}

/// `export.json`: what an export folder holds.
public struct ExportManifest: Codable, Sendable, Equatable {
    public static let fileName = "export.json"
    public static let schema = "lucid.export"

    public struct Video: Codable, Sendable, Equatable {
        public var file: String
        public var width: Int
        public var height: Int
        /// Frames a second, each frame on a fixed grid.
        public var frameRate: Int
        public var fastStart: Bool
    }

    public var schema = ExportManifest.schema
    public var version = 1
    /// The studio revision exported, 0 for the recording as it was recorded.
    public var revision: Int
    /// Seconds the export lasts; the clock of its audio, keyframes and annotations.
    public var duration: Double
    public var video: Video
    public var audio: String?
    public var keyframes: RecordingManifest.Keyframes?
    public var annotations: String

    public func write(in folder: URL) throws {
        try RecordingManifest.encoder().encode(self).write(
            to: folder.appending(path: Self.fileName), options: .atomic)
    }

    public static func read(in folder: URL) throws -> ExportManifest {
        try RecordingManifest.decoder().decode(Self.self, from: Data(contentsOf: folder.appending(path: fileName)))
    }
}
