import AppKit
import AVFoundation
import CoreImage
import Observation
import SwiftUI

/// A finished recording opened in the studio: the edited recording playing with its marks burned in, as the export
/// will show it, a timeline of its tracks, the studio edit with undo and redo, the marks, and Export.
///
/// Every edit is saved to project.json as a new revision and every mark to annotations.json; the recording's own
/// files are never written.
@MainActor
@Observable
public final class RecordingEditorModel {
    public let recording: LibraryRecording
    public private(set) var annotations: RecordingAnnotations?
    /// Set when annotations.json is there but cannot be read; redacting and export are then off.
    public private(set) var marksError: String?
    /// The studio edits; nil only when project.json is there but cannot be read.
    public private(set) var project: StudioProject?
    /// Set when project.json is there but cannot be read; editing and export are then off.
    public private(set) var projectError: String?
    /// Where the current edit puts each recording moment in the output.
    public private(set) var map: StudioTimeMap
    /// The pointer and typing track; nil for a camera-only recording or when cursor.json cannot be read.
    public let cursorTrack: CursorTrack?
    /// The pointer paths of `cursorTrack`, worked out once, so an edit does not read the whole track again.
    @ObservationIgnored private let cursorPaths: CursorPaths?
    /// How the current edit frames the picture and draws the pointer.
    public private(set) var frames: StudioFrames
    /// The zoom picked on the timeline, shown in the sidebar to change.
    public var selectedZoom: UUID?
    /// What a drag over the paused picture does.
    public var pictureDrag = PictureDrag.hide

    public enum PictureDrag: Hashable, Sendable { case hide, crop }
    /// Seconds into the output the player shows.
    public private(set) var outputTime: Double = 0
    public private(set) var isPlaying = false
    /// A span of recording time picked on the timeline, to cut or speed up.
    public var selection: TimeSpan?
    public var maskStyle = MaskStyle.solid
    public private(set) var exportProgress: Double?
    /// How big the export is and its frame rate, kept for the next recording.
    public var exportSettings = ExportSettings(resolution: .hd1080, frameRate: 60) {
        didSet { Self.saveExportSettings(exportSettings) }
    }
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    public private(set) var exported: URL?
    public internal(set) var message: String?
    /// Set while the last change to the marks could not be saved.
    public private(set) var unsaved = false
    /// Set while the last edit could not be saved to project.json.
    public private(set) var projectUnsaved = false

    public let player = AVPlayer()
    /// The camera's video: camera.mp4 beside the screen, or the recording's own video when it is camera-only.
    public var cameraFile: URL? {
        isCameraOnly ? recording.video : recording.manifest.camera.map { recording.folder.appending(path: $0.file) }
    }
    /// The screen's video; nil for a camera-only recording.
    public var screenFile: URL? { isCameraOnly ? nil : recording.video }
    public var isCameraOnly: Bool { recording.manifest.target.kind == .camera }

    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var itemTask: Task<Void, Never>?
    /// The latest keyframes rewrite; each waits for the one before, so the last to finish reads the newest marks.
    @ObservationIgnored private var keyframesTask: Task<Void, Never>?

    public init(recording: LibraryRecording) {
        self.recording = recording
        map = StudioTimeMap(edit: .none, duration: recording.manifest.duration)
        let cursorTrack = CursorTrack.read(in: recording.folder)
        self.cursorTrack = cursorTrack
        cursorPaths = cursorTrack.map { CursorPaths(track: $0, duration: recording.manifest.duration) }
        frames = StudioFrames(edit: .none, track: nil, duration: recording.manifest.duration)
        exportSettings = Self.savedExportSettings()
        let export = recording.folder.appending(path: RecordingExporter.exportFile)
        exported = FileManager.default.fileExists(atPath: export.path) ? export : nil
        load()
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) {
            [weak self] time in
            MainActor.assumeIsolated { self?.playerMoved(to: time) }
        }
    }

    public var duration: Double { recording.manifest.duration }
    public var edit: StudioEdit { project?.edit ?? .none }
    /// The recording moment the player shows.
    public var sourceTime: Double { map.source(at: outputTime) }
    public var canRedact: Bool { marksError == nil }
    /// Marks and edits stay as they are while an export runs, since it reads them once when it starts.
    public var canEditMarks: Bool { canRedact && exportProgress == nil }
    public var canEditTimeline: Bool { project != nil && exportProgress == nil }
    public var canUndo: Bool { canEditTimeline && project?.canUndo == true }
    public var canRedo: Bool { canEditTimeline && project?.canRedo == true }
    /// Off until the marks and edits shown are saved, since the export reads them from annotations.json and
    /// project.json.
    public var canExport: Bool { canRedact && project != nil && exportProgress == nil && !unsaved && !projectUnsaved }
    public var marks: [TimedMark] { annotations?.marks ?? [] }

    private func load() {
        do {
            annotations =
                try RecordingAnnotations.read(in: recording.folder)
                ?? RecordingAnnotations(
                    video: AnnotatedVideo(
                        name: recording.manifest.video.file, width: recording.manifest.video.width,
                        height: recording.manifest.video.height))
        } catch {
            marksError =
                "Lucid cannot read this recording's marks, so redacting and export are off. annotations.json is left as it is. \(error.localizedDescription)"
        }
        do {
            let project =
                try StudioProject.read(in: recording.folder)
                ?? StudioProject(video: recording.manifest.video.file, made: recording.manifest.createdAt)
            try project.checkLengths(duration: duration)
            self.project = project
        } catch {
            projectError =
                "Lucid cannot read this recording's edits, so editing and export are off. project.json is left as it is. \(error.localizedDescription)"
        }
        map = StudioTimeMap(edit: edit, duration: duration)
        frames = StudioFrames(edit: edit, paths: cursorPaths)
        rebuildPlayer(keeping: 0)
    }

    // MARK: Playback

    /// Stops playback, as when the studio window closes.
    public func pause() {
        player.pause()
        isPlaying = false
    }

    public func togglePlay() {
        if isPlaying {
            player.pause()
        } else {
            if outputTime >= map.outputDuration - 0.01 { seek(output: 0) }
            player.play()
        }
        isPlaying.toggle()
    }

    /// Shows output time `output`.
    public func seek(output: Double) {
        outputTime = min(max(0, output), map.outputDuration)
        player.seek(to: StudioComposition.time(outputTime), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// Shows recording moment `source`, or the next moment the output plays when it was trimmed or cut.
    public func seek(source: Double) {
        seek(output: nextOutput(atOrAfter: source))
    }

    /// Moves the player by `seconds` of output.
    public func step(by seconds: Double) { seek(output: outputTime + seconds) }

    private func nextOutput(atOrAfter source: Double) -> Double {
        if let output = map.output(at: source) { return output }
        return map.segments.first { $0.source.start >= source }?.outputStart ?? map.outputDuration
    }

    private func playerMoved(to time: CMTime) {
        guard time.isNumeric else { return }
        outputTime = min(time.seconds, map.outputDuration)
        if isPlaying, player.rate == 0 { isPlaying = false }
    }

    /// The camera's layout in the current edit; nil when the recording has no camera beside the screen.
    public var cameraLayout: CameraLayout? {
        recording.manifest.camera == nil || isCameraOnly ? nil : edit.camera ?? .standard
    }

    /// Where the picture and the camera sit in the player, at 1080p.
    public var previewCanvas: StudioCanvas {
        StudioCanvas(
            picture: PixelSize(width: recording.manifest.video.width, height: recording.manifest.video.height),
            style: edit.frame, camera: cameraLayout, resolution: .hd1080)
    }

    /// Plays the current edit as the export draws it, at the recording moment `source` or the next one kept.
    private func rebuildPlayer(keeping source: Double) {
        itemTask?.cancel()
        let map = map
        let output = nextOutput(atOrAfter: source)
        let scene = StudioScene(
            map: map, marks: annotations.map(map.mapped), frames: frames, canvas: previewCanvas, camera: cameraLayout,
            wallpaper: edit.frame?.background == .wallpaper ? Self.wallpaper : nil, frameRate: nil)
        let url = recording.video
        let camera = isCameraOnly ? nil : cameraFile
        itemTask = Task {
            guard let parts = try? await Self.playback(of: url, camera: camera, scene: scene), !Task.isCancelled
            else {
                return
            }
            let item = AVPlayerItem(asset: parts.composition)
            item.videoComposition = parts.video
            player.replaceCurrentItem(with: item)
            seek(output: output)
            if isPlaying { player.play() }
        }
    }

    /// The desktop wallpaper, read once, for the wallpaper background.
    static let wallpaper: CGImage? = StillEditorModel.currentWallpaper()

    /// What a player item of the edit needs: the composition, built once and not changed after.
    struct Playback: @unchecked Sendable {
        let composition: AVComposition
        let video: AVVideoComposition
    }

    /// The edit of the recording at `url`, with the camera at `camera` beside it, drawn through `scene` at 30 frames
    /// a second, as the export draws it.
    nonisolated static func playback(of url: URL, camera: URL?, scene: StudioScene) async throws -> Playback {
        let rendition = try await StudioRendition.make(
            screen: AVURLAsset(url: url), camera: camera.map { AVURLAsset(url: $0) }, scene: scene, frameRate: 30)
        return Playback(composition: rendition.composition, video: rendition.video)
    }

    /// The edit of the recording at `url` alone, at its own size, with the marks shown at each output time burned
    /// into the picture, framed and with the pointer drawn as `frames` says.
    nonisolated static func playback(
        of url: URL, map: StudioTimeMap, marks: RecordingAnnotations?, frames: StudioFrames
    ) async throws -> Playback {
        guard let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first else {
            throw RecordingExporter.Failure.noVideo
        }
        let size = try await track.load(.naturalSize)
        let canvas = StudioCanvas(
            picture: PixelSize(width: Int(size.width), height: Int(size.height)), style: nil, camera: nil,
            resolution: .recording)
        return try await playback(
            of: url, camera: nil,
            scene: StudioScene(
                map: map, marks: marks, frames: frames, canvas: canvas, camera: nil, wallpaper: nil, frameRate: nil))
    }

    // MARK: Edits

    /// Starts the output at the player's recording moment.
    public func trimStartHere() {
        apply(
            edit.trimmingStart(to: sourceTime, duration: duration),
            change: "Trimmed the start to \(Self.stamp(sourceTime))")
    }

    /// Ends the output at the player's recording moment.
    public func trimEndHere() {
        apply(
            edit.trimmingEnd(to: sourceTime, duration: duration), change: "Trimmed the end to \(Self.stamp(sourceTime))"
        )
    }

    public func setTrim(start: Double) {
        apply(edit.trimmingStart(to: start, duration: duration), change: "Trimmed the start to \(Self.stamp(start))")
    }

    public func setTrim(end: Double) {
        apply(edit.trimmingEnd(to: end, duration: duration), change: "Trimmed the end to \(Self.stamp(end))")
    }

    /// Removes the selected span.
    public func cutSelection() {
        guard let span = selection, span.length > 0 else { return }
        if apply(
            edit.cutting(span, duration: duration), change: "Cut \(Self.stamp(span.start))–\(Self.stamp(span.end))")
        {
            selection = nil
        }
    }

    /// Plays the selected span `rate` times faster.
    public func speedSelection(_ rate: Double) {
        guard let span = selection, span.length > 0 else { return }
        apply(
            edit.speeding(span, rate: rate, duration: duration),
            change: "Sped up \(Self.stamp(span.start))–\(Self.stamp(span.end)) \(Self.rateText(rate))")
    }

    public func restoreCut(at index: Int) {
        guard let cut = edit.cuts[safe: index] else { return }
        apply(edit.restoringCut(at: index), change: "Put back \(Self.stamp(cut.start))–\(Self.stamp(cut.end))")
    }

    public func restoreSpeed(at index: Int) {
        guard let speed = edit.speeds[safe: index] else { return }
        apply(
            edit.restoringSpeed(at: index),
            change: "Normal speed \(Self.stamp(speed.span.start))–\(Self.stamp(speed.span.end))")
    }

    public func undo() {
        guard canUndo else { return }
        changeProject { $0.undo() }
    }

    public func redo() {
        guard canRedo else { return }
        changeProject { $0.redo() }
    }

    /// Makes `edit` a new revision; false, with `tooShort` or a message that the edit would leave almost nothing,
    /// when there is no edit to make.
    @discardableResult
    func apply(_ edit: StudioEdit?, change: String, tooShort: String? = nil) -> Bool {
        guard canEditTimeline else { return false }
        guard let edit else {
            message =
                tooShort
                ?? "That would leave less than \(Self.stamp(StudioEdit.shortestOutput)) of the recording, so Lucid kept the edit as it was."
            return false
        }
        changeProject { $0.commit(edit, change: change) }
        return true
    }

    /// Changes the project, saves it, removes an export of an earlier edit and plays the new edit from the same
    /// recording moment.
    private func changeProject(_ change: (inout StudioProject) -> Void) {
        guard var project else { return }
        let before = project.current
        let source = sourceTime
        change(&project)
        guard project != self.project else { return }
        self.project = project
        message = nil
        do {
            try project.write(in: recording.folder)
            projectUnsaved = false
        } catch {
            projectUnsaved = true
            message =
                "Lucid could not save the edit, so export is off until a change saves: \(error.localizedDescription)"
        }
        if project.current != before {
            RecordingExporter.removeExport(in: recording.folder)
            exported = nil
        }
        map = StudioTimeMap(edit: project.edit, duration: duration)
        frames = StudioFrames(edit: project.edit, paths: cursorPaths)
        rebuildPlayer(keeping: source)
    }

    // MARK: Marks

    /// Adds a mask over `rect` of the output shown now, hiding that part of the picture for the whole recording.
    public func addMask(output rect: NormalizedRect) {
        addMask(frames.framing.source(ofOutput: rect, at: sourceTime))
    }

    /// Adds a mask over `rect`, in fractions of the picture, hiding it for the whole recording.
    public func addMask(_ rect: NormalizedRect) {
        guard canEditMarks, rect.width > 0.002, rect.height > 0.002 else { return }
        let mark = StillMark(shape: .mask(rect, maskStyle), color: RGBA(hex: 0x1C1C1E))
        annotations?.marks.append(TimedMark(mark: mark, start: 0, revision: project?.current))
        saved()
    }

    /// Changes when a mark shows: from `start` to `end` seconds of recording time, or to the end of the recording
    /// when `end` is nil.
    public func setRange(of id: UUID, start: Double, end: Double?) {
        guard canEditMarks, let index = annotations?.marks.firstIndex(where: { $0.id == id }) else { return }
        let start = min(max(0, start), duration)
        annotations?.marks[index].start = start
        annotations?.marks[index].end = end.map { max(start, min($0, duration)) }
        annotations?.marks[index].revision = project?.current
        saved()
    }

    public func delete(_ id: UUID) {
        guard canEditMarks else { return }
        annotations?.marks.removeAll { $0.id == id }
        saved()
    }

    /// Saves the marks, removes an export made before them and makes keyframes.webp again, so no file meant for
    /// sharing misses a mask.
    private func saved() {
        guard let annotations else { return }
        RecordingExporter.removeExport(in: recording.folder)
        exported = nil
        do {
            try annotations.write(in: recording.folder)
            unsaved = false
            message = nil
        } catch {
            unsaved = true
            message =
                "Lucid could not save the marks, so export is off until a change saves: \(error.localizedDescription)"
        }
        rebuildPlayer(keeping: sourceTime)
        let folder = recording.folder
        let previous = keyframesTask
        keyframesTask = Task {
            await previous?.value
            let manifest = try? await RecordingPackager.rewriteKeyframes(in: folder)
            if let missing = manifest?.missing.first(where: { $0.hasPrefix(RecordingPackager.keyframesFile) }) {
                message = missing
            }
        }
    }

    /// Exports the current edit in the background as `exportSettings` say, returning when it ends; `cancelExport`
    /// stops it.
    public func export() async {
        guard canExport else { return }
        player.pause()
        isPlaying = false
        exportProgress = 0
        message = nil
        let folder = recording.folder
        let settings = exportSettings
        let wallpaper = edit.frame?.background == .wallpaper ? Self.wallpaper : nil
        let task = Task {
            do {
                let url = try await RecordingExporter.export(folder: folder, settings: settings, wallpaper: wallpaper) {
                    share in
                    Task { @MainActor [weak self] in
                        if self?.exportProgress != nil { self?.exportProgress = share }
                    }
                }
                exported = url
            } catch is CancellationError {
                message = "Export cancelled; nothing was written."
            } catch {
                message =
                    Task.isCancelled
                    ? "Export cancelled; nothing was written." : RecordingController.message(for: error)
            }
            exportProgress = nil
        }
        exportTask = task
        await task.value
        exportTask = nil
    }

    /// Stops the export running now; it leaves no export folder.
    public func cancelExport() {
        exportTask?.cancel()
    }

    /// Seconds as `m:ss.cc`, as the timeline shows them.
    static func stamp(_ seconds: Double) -> String {
        let hundredths = Int((max(0, seconds) * 100).rounded())
        return String(format: "%d:%02d.%02d", hundredths / 6000, hundredths / 100 % 60, hundredths % 100)
    }

    static func rateText(_ rate: Double) -> String {
        rate == rate.rounded() ? "\(Int(rate))×" : String(format: "%.1f×", rate)
    }
}

extension RecordingEditorModel {
    private static let resolutionKey = "studioExportResolution"
    private static let frameRateKey = "studioExportFrameRate"

    static func savedExportSettings(defaults: UserDefaults = .standard) -> ExportSettings {
        let resolution = defaults.string(forKey: resolutionKey).flatMap(ExportSettings.Resolution.init) ?? .hd1080
        let rate = defaults.integer(forKey: frameRateKey)
        return ExportSettings(resolution: resolution, frameRate: ExportSettings.frameRates.contains(rate) ? rate : 60)
    }

    static func saveExportSettings(_ settings: ExportSettings, defaults: UserDefaults = .standard) {
        defaults.set(settings.resolution.rawValue, forKey: resolutionKey)
        defaults.set(settings.frameRate ?? 60, forKey: frameRateKey)
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

extension CGRect {
    /// The rectangle spanning two corners given in any order.
    init(corner a: CGPoint, _ b: CGPoint) {
        self.init(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
}
