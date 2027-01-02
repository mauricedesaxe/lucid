import AVFoundation

/// A camera Lucid can record.
public struct CameraDevice: Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String

    /// The cameras connected now, built-in first.
    public static func connected() -> [CameraDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external], mediaType: .video, position: .unspecified
        ).devices.map { CameraDevice(id: $0.uniqueID, name: $0.localizedName) }
    }

    /// The camera macOS picks when none is chosen.
    public static var defaultID: String? { AVCaptureDevice.default(for: .video)?.uniqueID }
}

/// Feeds the camera, and for a camera-only recording the microphone, into a RecordingWriter
/// through AVFoundation, which needs no Screen Recording permission.
///
/// AVFoundation stamps buffers on the capture session's clock; each is moved to the host clock
/// before it reaches the writer, so camera frames share the screen recording's timeline. Both
/// outputs arrive on one serial queue, the writer's, so the writer needs no lock.
final class CameraRecorder: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
    AVCaptureAudioDataOutputSampleBufferDelegate, RecordingTrack, @unchecked Sendable
{
    static let frameRate = 30

    let writer: RecordingWriter
    let session = AVCaptureSession()
    let deviceName: String
    private let queue = DispatchQueue(label: "io.github.mauricedesaxe.Lucid.camera", qos: .userInteractive)
    private let sessionQueue = DispatchQueue(label: "io.github.mauricedesaxe.Lucid.camera-session")
    private let video = AVCaptureVideoDataOutput()
    private let audio: AVCaptureAudioDataOutput?
    private let camera: AVCaptureDevice
    private let onFailure: @Sendable (String) -> Void
    private var failed = false
    private var observers: [any NSObjectProtocol] = []

    enum Failure: Error, Equatable, LocalizedError {
        case noCamera
        case noMicrophone
        case cannotUse(String)
        case didNotStart
        case disconnected
        case stopped(String)

        var errorDescription: String? {
            switch self {
            case .noCamera: "No camera is connected."
            case .noMicrophone: "No microphone is connected."
            case .cannotUse(let name): "Lucid cannot record from \(name)."
            case .didNotStart: "The camera did not start. Another app may be using it."
            case .disconnected: "The camera was disconnected."
            case .stopped(let reason): "The camera stopped: \(reason)"
            }
        }
    }

    /// A recorder for a camera, nil for the default one, writing to `url`. With `microphone` the
    /// microphone's sound goes into the same file.
    init(cameraID: String?, microphone: Bool, url: URL, onFailure: @escaping @Sendable (String) -> Void) throws {
        guard let camera = cameraID.flatMap(AVCaptureDevice.init(uniqueID:)) ?? AVCaptureDevice.default(for: .video)
        else { throw Failure.noCamera }
        self.camera = camera
        self.onFailure = onFailure
        deviceName = camera.localizedName

        session.beginConfiguration()
        let input = try AVCaptureDeviceInput(device: camera)
        guard session.canAddInput(input) else { throw Failure.cannotUse(camera.localizedName) }
        session.addInput(input)
        let size = try Self.configure(camera)
        video.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]
        guard session.canAddOutput(video) else { throw Failure.cannotUse(camera.localizedName) }
        session.addOutput(video)
        if microphone {
            guard let device = AVCaptureDevice.default(for: .audio) else { throw Failure.noMicrophone }
            let input = try AVCaptureDeviceInput(device: device)
            let output = AVCaptureAudioDataOutput()
            // The same format ScreenCaptureKit hands the writer, so its silence filler fits.
            output.audioSettings = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
                AVLinearPCMIsBigEndianKey: false,
            ]
            guard session.canAddInput(input), session.canAddOutput(output) else {
                throw Failure.cannotUse(device.localizedName)
            }
            session.addInput(input)
            session.addOutput(output)
            audio = output
        } else {
            audio = nil
        }
        session.commitConfiguration()

        writer = try RecordingWriter(
            url: url,
            options: .init(
                size: size, frameRate: Self.frameRate, systemAudio: false, microphone: microphone))
        super.init()
        video.setSampleBufferDelegate(self, queue: queue)
        audio?.setSampleBufferDelegate(self, queue: queue)
    }

    /// Picks the largest format up to 1920 by 1080 that runs at 30 fps and returns the size
    /// frames arrive at.
    private static func configure(_ camera: AVCaptureDevice) throws -> CaptureSize {
        func dimensions(_ format: AVCaptureDevice.Format) -> CMVideoDimensions {
            CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        }
        let rate = Double(frameRate)
        let best = camera.formats
            .filter { format in
                let size = dimensions(format)
                return size.width <= 1920 && size.height <= 1080
                    && format.videoSupportedFrameRateRanges.contains {
                        $0.minFrameRate <= rate && rate <= $0.maxFrameRate
                    }
            }
            .max {
                Int(dimensions($0).width) * Int(dimensions($0).height) < Int(dimensions($1).width)
                    * Int(dimensions($1).height)
            }
        if let best {
            try camera.lockForConfiguration()
            camera.activeFormat = best
            let interval = CMTime(value: 1, timescale: CMTimeScale(frameRate))
            camera.activeVideoMinFrameDuration = interval
            camera.activeVideoMaxFrameDuration = interval
            camera.unlockForConfiguration()
        }
        let size = dimensions(camera.activeFormat)
        return CaptureSize(width: max(2, Int(size.width) & ~1), height: max(2, Int(size.height) & ~1))
    }

    func start() async throws {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) {
                [weak self] note in
                guard let self else { return }
                let reason =
                    (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? "unknown error"
                queue.async { self.fail(Failure.stopped(reason)) }
            },
            center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: camera, queue: nil) {
                [weak self] _ in
                guard let self else { return }
                queue.async { self.fail(Failure.disconnected) }
            },
        ]
        let running = await withCheckedContinuation { continuation in
            sessionQueue.async { [self] in
                session.startRunning()
                continuation.resume(returning: session.isRunning)
            }
        }
        guard running else {
            removeObservers()
            throw Failure.didNotStart
        }
    }

    func begin(at host: CMTime) {
        queue.async { [self] in
            do { try writer.begin(at: host) } catch { fail(error) }
        }
    }

    func pause(at host: CMTime) { queue.async { [self] in writer.pause(at: host) } }
    func resume(at host: CMTime) { queue.async { [self] in writer.resume(at: host) } }

    /// Stops the camera and finishes the file at a host time.
    func stop(at host: CMTime) async throws -> RecordingWriter.Result {
        removeObservers()
        await withCheckedContinuation { continuation in
            sessionQueue.async { [self] in
                session.stopRunning()
                continuation.resume()
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                writer.finish(at: host) { continuation.resume(with: $0) }
            }
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        guard sample.isValid, !failed, let sample = onHostClock(sample) else { return }
        if output === video {
            guard let frame = sample.imageBuffer else { return }
            writer.appendFrame(frame, at: sample.presentationTimeStamp)
        } else {
            writer.appendAudio(sample, to: .microphone)
        }
        if let failure = writer.failure { fail(failure) }
    }

    /// The buffer restamped from the session's clock to the host clock; on most Macs the two are
    /// the same clock and the buffer is returned as it is.
    private func onHostClock(_ sample: CMSampleBuffer) -> CMSampleBuffer? {
        guard let clock = session.synchronizationClock else { return sample }
        let host = CMClockGetHostTimeClock()
        let pts = sample.presentationTimeStamp
        let shift = CMSyncConvertTime(pts, from: clock, to: host) - pts
        guard shift != .zero else { return sample }
        guard
            let timings = try? sample.sampleTimingInfos().map({ timing in
                CMSampleTimingInfo(
                    duration: timing.duration, presentationTimeStamp: timing.presentationTimeStamp + shift,
                    decodeTimeStamp: timing.decodeTimeStamp.isValid ? timing.decodeTimeStamp + shift : .invalid)
            })
        else { return nil }
        return try? CMSampleBuffer(copying: sample, withNewTiming: timings)
    }

    private func removeObservers() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }

    private func fail(_ error: any Error) {
        guard !failed else { return }
        failed = true
        onFailure(RecordingController.message(for: error))
    }
}
