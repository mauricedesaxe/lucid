import AVFoundation
import Observation
import ScreenCaptureKit

/// What a person picked in the New Recording window.
public struct RecordingSettings: Sendable, Equatable {
    public var systemAudio = true
    public var microphone = true
    public var frameRate = 60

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

    public private(set) var phase: Phase = .idle
    /// Seconds recorded so far, pauses left out.
    public private(set) var elapsed: TimeInterval = 0
    /// The display the recording is on, so its controls can sit there.
    public private(set) var displayID: CGDirectDisplayID?
    /// Goes up each time a recording lands in the library.
    public private(set) var libraryVersion = 0

    public let library: RecordingLibrary
    /// Brings the library window forward; the app sets it, since that window belongs to screenshots.
    @ObservationIgnored public var showLibrary: () -> Void = {}
    private var recorder: ScreenRecorder?
    private var pointer: PointerMonitor?
    private var timeline: RecordingTimeline?
    private var session: (folder: URL, createdAt: Date, target: RecordingManifest.Target)?
    private var ticker: Task<Void, Never>?

    public init(library: RecordingLibrary = .standard) {
        self.library = library
    }

    public func start(_ target: RecordingTarget, settings: RecordingSettings) async {
        guard !phase.isBusy else { return }
        phase = .preparing
        elapsed = 0
        do {
            if settings.microphone, await !AVCaptureDevice.requestAccess(for: .audio) {
                throw RecordingFailure.microphoneOff
            }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let resolved = try await ResolvedTarget.resolve(target, in: content)
            displayID = Self.display(of: target, resolved: resolved)
            let createdAt = Date()
            let folder = try library.newRecordingFolder(at: createdAt)
            let writer = try RecordingWriter(
                url: folder.appending(path: RecordingPackager.videoFile),
                options: .init(
                    size: resolved.size, frameRate: settings.frameRate, systemAudio: settings.systemAudio,
                    microphone: settings.microphone))
            let recorder = ScreenRecorder(
                target: resolved, writer: writer,
                microphoneID: settings.microphone ? AVCaptureDevice.default(for: .audio)?.uniqueID : nil,
                onStoppedBySystem: { [weak self] in Task { @MainActor in await self?.stop() } },
                onFailure: { [weak self] message in Task { @MainActor in self?.fail(message) } })
            try await recorder.start()
            self.recorder = recorder
            session = (folder, createdAt, .init(kind: target.kind, name: resolved.name))

            // A cancel or failure during the countdown replaces or clears the recorder.
            for second in stride(from: Self.countdownSeconds, to: 0, by: -1) {
                guard self.recorder === recorder else { return }
                phase = .countdown(second)
                try await Task.sleep(for: .seconds(1))
            }
            guard self.recorder === recorder else { return }
            let host = CMTime.hostNow
            recorder.begin(at: host)
            timeline = RecordingTimeline(start: host)
            let pointer = PointerMonitor()
            pointer.start()
            self.pointer = pointer
            phase = .recording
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

    public func togglePause() {
        let host = CMTime.hostNow
        switch phase {
        case .recording:
            recorder?.pause(at: host)
            timeline?.pause(at: host)
            phase = .paused
        case .paused:
            recorder?.resume(at: host)
            timeline?.resume(at: host)
            phase = .recording
        default:
            return
        }
        tick()
    }

    /// Stops and saves. Stopping during the countdown cancels without saving anything.
    public func stop() async {
        let host = CMTime.hostNow
        guard let recorder, let session else { return }
        if case .countdown = phase {
            await cancel()
            return
        }
        guard phase == .recording || phase == .paused else { return }
        switch await save(recorder, session, at: host, stoppedEarly: nil) {
        case .success: phase = .finished(session.folder)
        case .failure(let error): phase = .failed(Self.message(for: error))
        }
    }

    /// Finishes the file and packages it into the library. When nothing playable was written,
    /// the folder is removed.
    private func save(
        _ recorder: ScreenRecorder, _ session: (folder: URL, createdAt: Date, target: RecordingManifest.Target),
        at host: CMTime, stoppedEarly: String?
    ) async -> Result<Void, any Error> {
        phase = .saving
        let events = pointer?.stop() ?? CursorEvents()
        let typingAvailable = pointer?.typingAvailable ?? false
        reset()
        do {
            let result = try await recorder.stop(at: host)
            let cursor = events.track(timeline: result.timeline, sources: result.sources, typingAvailable: typingAvailable)
            try await RecordingPackager.package(.init(
                folder: session.folder, createdAt: session.createdAt, target: session.target,
                options: recorder.writer.options, result: result, cursor: cursor, stoppedEarly: stoppedEarly))
            libraryVersion += 1
            return .success(())
        } catch {
            if !FileManager.default.fileExists(atPath: session.folder.appending(path: RecordingManifest.fileName).path) {
                try? FileManager.default.removeItem(at: session.folder)
            }
            return .failure(error)
        }
    }

    private func cancel() async {
        guard let recorder, let session else { return }
        reset()
        phase = .idle
        _ = try? await recorder.stop(at: .hostNow)
        try? FileManager.default.removeItem(at: session.folder)
    }

    /// Capture failed. Once recording has begun, what was recorded is finished and kept in the
    /// library; before that there is nothing to keep.
    private func fail(_ message: String) {
        guard phase.isBusy, phase != .saving else { return }
        let host = CMTime.hostNow
        let recorder = recorder
        let session = session
        let began = phase == .recording || phase == .paused
        guard began, let recorder, let session else {
            reset()
            phase = .failed(message)
            Task {
                _ = try? await recorder?.stop(at: .hostNow)
                if let folder = session?.folder { try? FileManager.default.removeItem(at: folder) }
            }
            return
        }
        // Saving starts now, so a Stop before the task runs cannot finish the writer twice.
        phase = .saving
        Task {
            switch await save(recorder, session, at: host, stoppedEarly: message) {
            case .success: phase = .failed("\(message) What was recorded until then is in your library.")
            case .failure: phase = .failed(message)
            }
        }
    }

    private func reset() {
        ticker?.cancel()
        ticker = nil
        recorder = nil
        // Stopping removes the typing tap, which must not outlive the monitor it reports to.
        _ = pointer?.stop()
        pointer = nil
        timeline = nil
        session = nil
    }

    private func tick() {
        if let timeline { elapsed = timeline.elapsed(at: .hostNow).seconds }
    }

    private static func display(of target: RecordingTarget, resolved: ResolvedTarget) -> CGDirectDisplayID? {
        switch target {
        case .display(let id), .region(let id, _): return id
        case .window:
            var display = CGDirectDisplayID()
            var count: UInt32 = 0
            let centre = CGPoint(x: resolved.screenRect.midX, y: resolved.screenRect.midY)
            return CGGetDisplaysWithPoint(centre, 1, &display, &count) == .success && count > 0 ? display : nil
        }
    }

    nonisolated static func message(for error: any Error) -> String {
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

    var errorDescription: String? {
        switch self {
        case .microphoneOff: "Microphone is off for Lucid. Turn it on in System Settings, or record without it."
        }
    }
}
