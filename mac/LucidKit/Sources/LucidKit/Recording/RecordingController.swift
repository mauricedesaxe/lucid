import AVFoundation
import Carbon.HIToolbox
import Observation
import ScreenCaptureKit

/// What a person picked in the New Recording window.
public struct RecordingSettings: Sendable, Equatable {
    public var systemAudio = true
    public var microphone = true
    public var frameRate = 60
    /// Records the camera beside the screen, into camera.mp4.
    public var camera = false
    /// The camera to record, beside the screen or alone; nil for the Mac's default camera.
    public var cameraID: String?
    /// Areas to redact from the whole recording, in global points from the top-left of the main
    /// display, picked before it starts.
    public var redactions: [CGRect] = []

    public init() {}
}

/// Runs one recording at a time: countdown, recording, pause, stop and saving to the library.
@MainActor
@Observable
public final class RecordingController {
    public enum Phase: Equatable, Sendable {
        case idle
        case preparing
        case countdown(Int)
        case recording
        case paused
        case saving
        case finished(URL)
        case failed(String)

        /// True from the moment a recording is asked for until it is saved or fails.
        public var isBusy: Bool {
            switch self {
            case .preparing, .countdown, .recording, .paused, .saving: true
            case .idle, .finished, .failed: false
            }
        }
    }

    public static let countdownSeconds = 3
    /// How often Lucid looks again for room to make a fragmented recording fast start.
    public static let fastStartRetry: Duration = .seconds(60)

    public private(set) var phase: Phase = .idle
    /// Seconds recorded so far, pauses left out.
    public private(set) var elapsed: TimeInterval = 0
    /// The display the recording is on, so its controls can sit there.
    public private(set) var displayID: CGDirectDisplayID?
    /// Goes up each time a recording lands in the library.
    public private(set) var libraryVersion = 0
    /// True while the drawing overlay is over the recorded display.
    public private(set) var isDrawing = false
    /// What a drag on the overlay draws, and in which colour.
    public var drawTool = MarkTool.ink
    public var drawColor = MarkPalette.colors[0]
    /// Why the marks could not be saved, when the last save failed.
    public private(set) var marksFailure: String?

    /// Turns the drawing overlay on and off while recording.
    public static let drawShortcut = Shortcut(keyCode: UInt32(kVK_ANSI_7), modifiers: [.command, .shift])

    public let library: RecordingLibrary
    /// Brings the library window forward; the app sets it, since that window belongs to screenshots.
    @ObservationIgnored public var showLibrary: () -> Void = {}
    private var capture: Capture?
    private var pointer: PointerMonitor?
    private var ticker: Task<Void, Never>?
    private let preview = CameraPreview()
    private let overlay = InkOverlay()
    @ObservationIgnored private var drawHotKey: GlobalHotKey?
    /// Saved recordings still fragmented because their disk had no room for the fast-start copy.
    private var fragmented: Set<URL> = []
    private(set) var fastStartPass: Task<Void, Never>?
    /// How often a recording saved fragmented on Stop is tried again; shortened by tests.
    @ObservationIgnored var fastStartInterval = fastStartRetry

    /// One recording's captures and where it is saved. Exactly one of `screen` and a camera-only
    /// `camera` writes recording.mp4; a camera beside the screen writes camera.mp4.
    @MainActor private final class Capture {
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
            guard let screen else { return (try camera!.get(), nil) }
            return (try await screen.stop(at: host), camera)
        }
    }

    public init(library: RecordingLibrary = .standard) {
        self.library = library
    }

    /// Saves to the library every recording Lucid quit before saving. Run once at launch; the
    /// folders are picked before anything else runs, so a recording started meanwhile is left alone.
    public func recoverInterrupted() async {
        let folders = library.interruptedFolders().filter { $0 != capture?.folder }
        guard !folders.isEmpty else { return }
        if await !RecordingRecovery.recover(folders).isEmpty { libraryVersion += 1 }
    }

    /// Makes fast start every recording in the library saved fragmented because its disk had no
    /// room for the fast-start copy, and returns once none is left. Run at launch, after
    /// `recoverInterrupted`. While a recording waits for disk space, it looks again every
    /// `interval`; no copy starts while a recording is being made or saved, whose disk space it
    /// could take.
    public func finishFastStart(retryingEvery interval: Duration = fastStartRetry) async {
        fragmented.formUnion(library.recordings().filter { !$0.manifest.isFastStart }.map(\.folder))
        await retryFastStart(every: interval).value
    }

    /// The pass that works through `fragmented`, started unless it is already running.
    private func retryFastStart(every interval: Duration) -> Task<Void, Never> {
        if let fastStartPass { return fastStartPass }
        let pass = Task { [weak self] in
            while let self {
                for folder in self.fragmented.sorted(by: { $0.path < $1.path }) where !self.phase.isBusy {
                    let outcome = await RecordingRecovery.finishFastStart(in: folder)
                    if outcome == .waitingForSpace { continue }
                    self.fragmented.remove(folder)
                    if outcome == .fastStart { self.libraryVersion += 1 }
                }
                if self.fragmented.isEmpty {
                    self.fastStartPass = nil
                    return
                }
                try? await Task.sleep(for: interval)
            }
        }
        fastStartPass = pass
        return pass
    }

    public func start(_ target: RecordingTarget, settings: RecordingSettings) async {
        guard !phase.isBusy else { return }
        phase = .preparing
        elapsed = 0
        do {
            if target == .camera || settings.camera, await !AVCaptureDevice.requestAccess(for: .video) {
                throw RecordingFailure.cameraOff
            }
            if settings.microphone, await !AVCaptureDevice.requestAccess(for: .audio) {
                throw RecordingFailure.microphoneOff
            }
            let capture = try await makeCapture(target, settings: settings)
            self.capture = capture
            if let camera = capture.camera { preview.show(camera.session, on: displayID) }

            // A cancel or failure during the countdown replaces or clears the capture.
            for second in stride(from: Self.countdownSeconds, to: 0, by: -1) {
                guard self.capture === capture else { return }
                phase = .countdown(second)
                try await Task.sleep(for: .seconds(1))
            }
            guard self.capture === capture else { return }
            try capture.clock.begin(at: .hostNow)
            if capture.screen != nil {
                let pointer = PointerMonitor()
                pointer.start()
                self.pointer = pointer
            }
            phase = .recording
            if capture.marks != nil { registerDrawShortcut() }
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    self?.tick()
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
        } catch {
            fail(Self.message(for: error))
        }
    }

    /// Starts every capture a recording needs, in a new library folder. When one cannot start,
    /// those already started are stopped and the folder is removed.
    private func makeCapture(_ target: RecordingTarget, settings: RecordingSettings) async throws -> Capture {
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

    /// Turns the drawing overlay on or off. Turning it off ends every mark on it at this moment
    /// of the recording.
    public func toggleDrawing() {
        guard phase == .recording || phase == .paused, let capture, let marks = capture.marks else { return }
        if overlay.isShown {
            overlay.hide()
            marks.hideAll(at: recordingTime(capture))
            isDrawing = false
        } else {
            let screen = NSScreen.screens.first { $0.displayID == displayID } ?? NSScreen.main
            guard let screen else { return }
            overlay.show(
                on: screen, tool: { [weak self] in self?.drawTool ?? .ink },
                color: { [weak self] in self?.drawColor ?? MarkPalette.colors[0] }, source: capture.source
            ) { [weak self, weak capture] mark, source in
                guard let self, let capture, let marks = capture.marks else { return }
                marks.add(mark, at: self.recordingTime(capture), source: source)
                self.marksFailure = marks.saveFailure
                self.overlay.showMarks(marks.shown)
            }
            isDrawing = true
        }
        marksFailure = marks.saveFailure
    }

    /// True when the recording has a screen to draw on.
    public var canDraw: Bool { capture?.marks != nil }

    /// Seconds recorded by now, pauses left out: where a mark drawn now lands in the video.
    private func recordingTime(_ capture: Capture) -> Double {
        capture.clock.timeline?.elapsed(at: .hostNow).seconds ?? 0
    }

    private func registerDrawShortcut() {
        let hotKey = drawHotKey ?? GlobalHotKey { [weak self] in self?.toggleDrawing() }
        drawHotKey = hotKey
        hotKey.register(Self.drawShortcut)
    }

    public func togglePause() {
        let host = CMTime.hostNow
        switch phase {
        case .recording:
            capture?.clock.pause(at: host)
            phase = .paused
        case .paused:
            capture?.clock.resume(at: host)
            phase = .recording
        default:
            return
        }
        tick()
    }

    /// Stops and saves. Stopping during the countdown cancels without saving anything.
    public func stop() async {
        let host = CMTime.hostNow
        guard let capture else { return }
        if case .countdown = phase {
            await cancel()
            return
        }
        guard phase == .recording || phase == .paused else { return }
        await save(capture, at: host, stoppedEarly: nil)
    }

    /// Finishes the files and saves them to the library, then shows how it went. A recording
    /// that stopped early, from a capture or writer failure, keeps what reached the disk.
    private func save(_ capture: Capture, at host: CMTime, stoppedEarly: String?) async {
        phase = .saving
        let events = pointer?.stop() ?? CursorEvents()
        let typingAvailable = pointer?.typingAvailable ?? false
        // Marks still on the overlay stay to the end of the recording.
        capture.marks?.save()
        reset()
        var reason = stoppedEarly
        do {
            let result = try await capture.stop(at: host)
            let cameraResult: RecordingWriter.Result? = try? result.camera?.get()
            if reason == nil, let failure = result.main.failure ?? cameraResult?.failure {
                reason = Self.message(for: failure)
            }
            let main = (capture.screen?.writer ?? capture.camera?.writer)!
            let cursor =
                capture.screen == nil
                ? nil
                : events.track(
                    timeline: result.main.timeline, sources: result.main.sources, typingAvailable: typingAvailable)
            let camera =
                capture.screen == nil
                ? nil
                : capture.camera.map { camera in
                    RecordingPackager.CameraFile(
                        device: camera.deviceName, options: camera.writer.options, result: result.camera)
                }
            try await saveToLibrary(
                .init(
                    folder: capture.folder, createdAt: capture.createdAt, target: capture.target,
                    options: main.options, result: result.main, cursor: cursor, camera: camera, stoppedEarly: reason))
            if let reason {
                phase = .failed("\(reason) What was recorded until then is in your library.")
            } else {
                phase = .finished(capture.folder)
            }
        } catch RecordingPackager.Failure.nothingRecorded {
            phase = .failed(reason ?? Self.message(for: RecordingPackager.Failure.nothingRecorded))
        } catch {
            let message = [reason, Self.message(for: error)].compactMap(\.self).joined(separator: " ")
            if await RecordingPackager.hasPlayableVideo(capture.folder.appending(path: RecordingPackager.videoFile)) {
                // Still marked in progress, so the next launch saves it.
                phase = .failed(
                    "\(message) The video is kept, and Lucid adds it to your library the next time it opens.")
            } else {
                try? FileManager.default.removeItem(at: capture.folder)
                phase = .failed(message)
            }
        }
    }

    /// Saves a stopped recording's files to the library and, when its disk had no room for the
    /// fast-start copy, queues it to be made fast start once there is.
    @discardableResult
    func saveToLibrary(_ input: RecordingPackager.Input) async throws -> RecordingManifest {
        let manifest = try await RecordingPackager.save(input)
        libraryVersion += 1
        if !manifest.isFastStart {
            fragmented.insert(input.folder)
            _ = retryFastStart(every: fastStartInterval)
        }
        return manifest
    }

    private func cancel() async {
        guard let capture else { return }
        reset()
        phase = .idle
        _ = try? await capture.stop(at: .hostNow)
        try? FileManager.default.removeItem(at: capture.folder)
    }

    /// Capture or writing failed. Once recording has begun, what was recorded is finished and
    /// kept in the library; before that there is nothing to keep.
    private func fail(_ message: String) {
        guard phase.isBusy, phase != .saving else { return }
        let host = CMTime.hostNow
        let capture = capture
        let began = phase == .recording || phase == .paused
        guard began, let capture else {
            reset()
            phase = .failed(message)
            Task {
                _ = try? await capture?.stop(at: .hostNow)
                if let folder = capture?.folder { try? FileManager.default.removeItem(at: folder) }
            }
            return
        }
        // Saving starts now, so a Stop before the task runs cannot finish the writer twice.
        phase = .saving
        Task { await save(capture, at: host, stoppedEarly: message) }
    }

    private func reset() {
        ticker?.cancel()
        ticker = nil
        capture = nil
        preview.close()
        overlay.hide()
        isDrawing = false
        drawHotKey?.register(nil)
        // Stopping removes the typing tap, which must not outlive the monitor it reports to.
        _ = pointer?.stop()
        pointer = nil
    }

    private func tick() {
        if let timeline = capture?.clock.timeline { elapsed = timeline.elapsed(at: .hostNow).seconds }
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

    /// A whole sentence, since a message is followed by what happened to the recording, and
    /// macOS's own error descriptions can lack a full stop.
    nonisolated static func message(for error: any Error) -> String {
        let text = description(of: error)
        return text.last.map { ".!?".contains($0) } == true ? text : text + "."
    }

    private nonisolated static func description(of error: any Error) -> String {
        if let failure = error as? LocalizedError, let description = failure.errorDescription { return description }
        if (error as NSError).domain == SCStreamErrorDomain,
            (error as NSError).code == SCStreamError.userDeclined.rawValue
        {
            return PermissionState.notGranted.guidance(for: .screenRecording)
        }
        return error.localizedDescription
    }
}

enum RecordingFailure: Error, LocalizedError {
    case microphoneOff
    case cameraOff

    var errorDescription: String? {
        switch self {
        case .microphoneOff: "Microphone is off for Lucid. Turn it on in System Settings, or record without it."
        case .cameraOff: "Camera is off for Lucid. Turn it on in System Settings, or record without it."
        }
    }
}
