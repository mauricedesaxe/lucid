import AVFoundation
import ScreenCaptureKit

/// Feeds ScreenCaptureKit's screen, system audio and microphone buffers into a RecordingWriter.
///
/// All three outputs arrive on one serial queue, the writer's, so they reach it in order and
/// the writer needs no lock.
final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate, RecordingTrack, @unchecked Sendable {
    let writer: RecordingWriter
    private let queue = DispatchQueue(label: "io.github.mauricedesaxe.Lucid.recording", qos: .userInteractive)
    private let filter: SCContentFilter
    private let configuration: SCStreamConfiguration
    private var stream: SCStream?
    private let followsWindow: Bool
    private let onFailure: @Sendable (String) -> Void
    private let onStoppedBySystem: @Sendable () -> Void
    private var failed = false

    init(
        target: ResolvedTarget, writer: RecordingWriter, microphoneID: String?,
        onStoppedBySystem: @escaping @Sendable () -> Void, onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.writer = writer
        self.onFailure = onFailure
        self.onStoppedBySystem = onStoppedBySystem
        followsWindow = target.filter.style == .window
        let options = writer.options
        let configuration = SCStreamConfiguration()
        configuration.width = options.size.width
        configuration.height = options.size.height
        if let sourceRect = target.sourceRect { configuration.sourceRect = sourceRect }
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(options.frameRate))
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.queueDepth = 8
        configuration.showsCursor = false
        configuration.capturesAudio = options.systemAudio
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        configuration.captureMicrophone = options.microphone
        configuration.microphoneCaptureDeviceID = microphoneID
        filter = target.filter
        self.configuration = configuration
        super.init()
        writer.noteSource(target.screenRect, at: .hostNow)
    }

    func start() async throws {
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        self.stream = stream
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if writer.options.systemAudio { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
        if writer.options.microphone { try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue) }
        try await stream.startCapture()
    }

    func begin(at host: CMTime) {
        queue.async { [self] in
            do { try writer.begin(at: host) } catch { fail(RecordingController.message(for: error)) }
        }
    }

    func pause(at host: CMTime) { queue.async { [self] in writer.pause(at: host) } }
    func resume(at host: CMTime) { queue.async { [self] in writer.resume(at: host) } }

    /// Stops capture and finishes the file at a host time.
    func stop(at host: CMTime) async throws -> RecordingWriter.Result {
        try? await stream?.stopCapture()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                writer.finish(at: host) { continuation.resume(with: $0) }
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sample.isValid, !failed else { return }
        switch type {
        case .screen:
            guard
                let info =
                    (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]])?.first,
                let status = (info[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:)), status == .complete,
                let frame = sample.imageBuffer
            else { return }
            if followsWindow, let rect = (info[.screenRect] as CFTypeRef?).flatMap(Self.rect) {
                writer.noteSource(rect, at: sample.presentationTimeStamp)
            }
            writer.appendFrame(frame, at: sample.presentationTimeStamp)
        case .audio:
            writer.appendAudio(sample, to: .systemAudio)
        case .microphone:
            writer.appendAudio(sample, to: .microphone)
        @unknown default:
            return
        }
        if let failure = writer.failure { fail(RecordingController.message(for: failure)) }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        // Stopping from macOS's own screen recording control is a stop, not a failure.
        if (error as NSError).domain == SCStreamErrorDomain,
            (error as NSError).code == SCStreamError.userStopped.rawValue
        {
            onStoppedBySystem()
            return
        }
        queue.async { [self] in fail(RecordingController.message(for: error)) }
    }

    private func fail(_ message: String) {
        guard !failed else { return }
        failed = true
        onFailure(message)
    }

    private static func rect(_ value: CFTypeRef) -> CGRect? {
        guard CFGetTypeID(value) == CFDictionaryGetTypeID() else { return nil }
        return CGRect(dictionaryRepresentation: value as! CFDictionary)
    }
}
