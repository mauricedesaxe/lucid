import AVFoundation
import ScreenCaptureKit

extension RecordingController {
    /// One recording's captures and where it is saved. Exactly one of `screen` and a camera-only
    /// `camera` writes recording.mp4; a camera beside the screen writes camera.mp4.
    @MainActor final class Capture {
        let screen: ScreenRecorder?
        let camera: CameraRecorder?
        let clock: RecordingClock
        let folder: URL
        let createdAt: Date
        let target: RecordingManifest.Target
        /// Marks drawn while recording and areas to redact; nil for a camera-only recording.
        let marks: LiveMarks?
        /// Where the recorded picture is on screen now, in global points.
        let source: () -> CGRect?

        init(
            screen: ScreenRecorder?, camera: CameraRecorder?, folder: URL, createdAt: Date,
            target: RecordingManifest.Target,
            marks: LiveMarks? = nil, source: @escaping () -> CGRect? = { nil }
        ) {
            self.screen = screen
            self.camera = camera
            self.folder = folder
            self.createdAt = createdAt
            self.target = target
            self.marks = marks
            self.source = source
            clock = RecordingClock(tracks: [screen, camera].compactMap { $0 })
        }

        /// Stops every capture at one host time: the screen's result, else the camera's, and the
        /// camera's own outcome when it recorded beside the screen.
        func stop(at host: CMTime) async throws -> (
            main: RecordingWriter.Result, camera: Result<RecordingWriter.Result, any Error>?
        ) {
            var camera: Result<RecordingWriter.Result, any Error>?
            if let recorder = self.camera {
                do { camera = .success(try await recorder.stop(at: host)) } catch { camera = .failure(error) }
            }
            guard let screen else {
                guard let camera else { preconditionFailure("A capture has a screen or a camera") }
                return (try camera.get(), nil)
            }
            return (try await screen.stop(at: host), camera)
        }
    }
    /// Starts every capture a recording needs, in a new library folder. When one cannot start,
    /// those already started are stopped and the folder is removed.
    func makeCapture(_ target: RecordingTarget, settings: RecordingSettings) async throws -> Capture {
        let onFailure: @Sendable (String) -> Void = { [weak self] message in Task { @MainActor in self?.fail(message) }
        }
        let createdAt = Date()
        let folder = try library.newRecordingFolder(at: createdAt)
        var camera: CameraRecorder?
        do {
            if target == .camera {
                displayID = nil
                let recorder = try CameraRecorder(
                    cameraID: settings.cameraID, microphone: settings.microphone,
                    url: folder.appending(path: RecordingPackager.videoFile), onFailure: onFailure)
                let manifestTarget = RecordingManifest.Target(kind: .camera, name: recorder.deviceName)
                try RecordingSession(createdAt: createdAt, target: manifestTarget, options: recorder.writer.options)
                    .start(in: folder)
                try await recorder.start()
                return Capture(
                    screen: nil, camera: recorder, folder: folder, createdAt: createdAt, target: manifestTarget)
            }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let resolved = try await ResolvedTarget.resolve(target, in: content)
            displayID = Self.display(of: target, resolved: resolved)
            if settings.camera {
                // The microphone is recorded with the screen, so the camera's file stays silent.
                camera = try CameraRecorder(
                    cameraID: settings.cameraID, microphone: false,
                    url: folder.appending(path: RecordingPackager.cameraFile), onFailure: onFailure)
            }
            let options = RecordingWriter.Options(
                size: resolved.size, frameRate: settings.frameRate, systemAudio: settings.systemAudio,
                microphone: settings.microphone)
            let manifestTarget = RecordingManifest.Target(kind: target.kind, name: resolved.name)
            let screenRect = resolved.screenRect
            let source: () -> CGRect? =
                if case .window(let id) = target {
                    { currentWindowFrame(id) ?? screenRect }
                } else {
                    { screenRect }
                }
            // The areas to redact are saved before anything is captured, so keyframes made even
            // after a quit hide them.
            let marks = try LiveMarks(
                folder: folder,
                video: AnnotatedVideo(
                    name: RecordingPackager.videoFile, width: options.size.width, height: options.size.height),
                redactions: Self.redactionMarks(settings.redactions, over: screenRect))
            try RecordingSession(
                createdAt: createdAt, target: manifestTarget, options: options,
                camera: camera.map { .init(device: $0.deviceName, options: $0.writer.options) }
            ).start(in: folder)
            try await camera?.start()
            let writer = try RecordingWriter(url: folder.appending(path: RecordingPackager.videoFile), options: options)
            let screen = ScreenRecorder(
                target: resolved, writer: writer,
                microphoneID: settings.microphone ? AVCaptureDevice.default(for: .audio)?.uniqueID : nil,
                onStoppedBySystem: { [weak self] in Task { @MainActor in await self?.stop() } },
                onFailure: onFailure)
            try await screen.start()
            return Capture(
                screen: screen, camera: camera, folder: folder, createdAt: createdAt, target: manifestTarget,
                marks: marks,
                source: source)
        } catch {
            _ = try? await camera?.stop(at: .hostNow)
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Solid masks for the whole recording over the parts of `areas` inside the recorded picture.
    static func redactionMarks(_ areas: [CGRect], over picture: CGRect) -> [TimedMark] {
        let source = SourceRect(picture)
        return areas.compactMap { area in
            source.normalized(area).map { rect in
                TimedMark(
                    mark: StillMark(shape: .mask(rect, .solid), color: RGBA(hex: 0x1C1C1E)), start: 0, source: source)
            }
        }
    }
    private static func display(of target: RecordingTarget, resolved: ResolvedTarget) -> CGDirectDisplayID? {
        switch target {
        case .display(let id), .region(let id, _): return id
        case .camera: return nil
        case .window:
            var display = CGDirectDisplayID()
            var count: UInt32 = 0
            let centre = CGPoint(x: resolved.screenRect.midX, y: resolved.screenRect.midY)
            return CGGetDisplaysWithPoint(centre, 1, &display, &count) == .success && count > 0 ? display : nil
        }
    }
}
