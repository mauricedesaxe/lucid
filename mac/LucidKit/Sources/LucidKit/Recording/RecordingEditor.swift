import AppKit
import AVFoundation
import Observation
import SwiftUI

/// A finished recording opened to redact areas and export it: the picture at any moment with its marks burned
/// in, as the export will show it.
@MainActor
@Observable
public final class RecordingEditorModel {
    public let recording: LibraryRecording
    public private(set) var annotations: RecordingAnnotations?
    /// Set when annotations.json is there but cannot be read; redacting and export are then off.
    public private(set) var marksError: String?
    /// Seconds into the recording the picture shows.
    public var time: Double = 0
    public private(set) var frame: CGImage?
    public var maskStyle = MaskStyle.solid
    public private(set) var exportProgress: Double?
    public private(set) var exported: URL?
    public private(set) var message: String?

    @ObservationIgnored private let generator: AVAssetImageGenerator
    @ObservationIgnored private var frameTask: Task<Void, Never>?
    @ObservationIgnored private var frameLength = 1.0 / 30
    /// The latest keyframes rewrite; each waits for the one before, so the last to finish reads the newest marks.
    @ObservationIgnored private var keyframesTask: Task<Void, Never>?

    public init(recording: LibraryRecording) {
        self.recording = recording
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: recording.video))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = CGSize(width: 1920, height: 1920)
        self.generator = generator
        let export = recording.folder.appending(path: RecordingExporter.exportFile)
        exported = FileManager.default.fileExists(atPath: export.path) ? export : nil
        load()
    }

    public var duration: Double { recording.manifest.duration }
    public var canRedact: Bool { marksError == nil }
    /// Marks stay as they are while an export runs, since it reads them once when it starts.
    public var canEditMarks: Bool { canRedact && exportProgress == nil }
    /// Off until the marks shown are saved, since the export reads them from annotations.json.
    public var canExport: Bool { canRedact && exportProgress == nil && !unsaved }
    /// Set while the last change to the marks could not be saved.
    public private(set) var unsaved = false
    public var marks: [TimedMark] { annotations?.marks ?? [] }

    private func load() {
        do {
            annotations = try RecordingAnnotations.read(in: recording.folder)
                ?? RecordingAnnotations(video: AnnotatedVideo(
                    name: recording.manifest.video.file, width: recording.manifest.video.width, height: recording.manifest.video.height))
        } catch {
            marksError = "Lucid cannot read this recording's marks, so redacting and export are off. annotations.json is left as it is. \(error.localizedDescription)"
        }
        Task {
            frameLength = await RecordingPackager.frameDuration(of: AVURLAsset(url: recording.video))
            refreshFrame()
        }
    }

    /// Draws the picture at `time` again with the marks shown then.
    public func refreshFrame() {
        frameTask?.cancel()
        let time = min(max(0, time), duration)
        let annotations = annotations
        let canShow = marksError == nil
        let generator = generator
        let frameLength = frameLength
        frameTask = Task {
            guard canShow,
                let (image, actual) = try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)),
                !Task.isCancelled
            else { return }
            let marks = annotations?.marks(atStill: time, frameAt: actual.seconds, frameLength: frameLength) ?? []
            frame = StillMarkRenderer.burn(marks, into: image)?.image
        }
    }

    /// Adds a mask over `rect`, in fractions of the picture, hiding it for the whole recording.
    public func addMask(_ rect: NormalizedRect) {
        guard canEditMarks, rect.width > 0.002, rect.height > 0.002 else { return }
        let mark = StillMark(shape: .mask(rect, maskStyle), color: RGBA(hex: 0x1C1C1E))
        annotations?.marks.append(TimedMark(mark: mark, start: 0))
        saved()
    }

    /// Changes when a mark shows: from `start` to `end` seconds, or to the end of the recording when `end` is nil.
    public func setRange(of id: UUID, start: Double, end: Double?) {
        guard canEditMarks, let index = annotations?.marks.firstIndex(where: { $0.id == id }) else { return }
        let start = min(max(0, start), duration)
        annotations?.marks[index].start = start
        annotations?.marks[index].end = end.map { max(start, min($0, duration)) }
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
            message = "Lucid could not save the marks, so export is off until a change saves: \(error.localizedDescription)"
        }
        refreshFrame()
        let folder = recording.folder
        let previous = keyframesTask
        keyframesTask = Task {
            await previous?.value
            let manifest = try? await RecordingPackager.rewriteKeyframes(in: folder)
            if let missing = manifest?.missing.first(where: { $0.hasPrefix(RecordingPackager.keyframesFile) }) { message = missing }
        }
    }

    public func export() async {
        guard canExport else { return }
        exportProgress = 0
        message = nil
        do {
            let url = try await RecordingExporter.export(folder: recording.folder) { share in
                Task { @MainActor [weak self] in
                    if self?.exportProgress != nil { self?.exportProgress = share }
                }
            }
            exported = url
        } catch {
            message = RecordingController.message(for: error)
        }
        exportProgress = nil
    }
}

/// The recording editor: the picture with a scrubber, drag to hide an area, the marks with when they show, and
/// Export.
public struct RecordingEditorView: View {
    @Bindable var model: RecordingEditorModel
    @State private var dragStart: CGPoint?
    @State private var dragRect: CGRect?

    public init(model: RecordingEditorModel) {
        self.model = model
    }

    public var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 10) {
                picture
                HStack {
                    Text(RecordingControlsView.clock(model.time)).monospacedDigit()
                    Slider(value: $model.time, in: 0...max(model.duration, 0.01))
                        .onChange(of: model.time) { model.refreshFrame() }
                        .accessibilityIdentifier("scrubber")
                    Text(RecordingControlsView.clock(model.duration)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            sidebar.frame(width: 300)
        }
        .frame(minWidth: 900, minHeight: 520)
    }

    private var picture: some View {
        GeometryReader { geometry in
            let fitted = fit(in: geometry.size)
            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.85)
                if let frame = model.frame {
                    Image(decorative: frame, scale: 1)
                        .resizable()
                        .frame(width: fitted.width, height: fitted.height)
                        .offset(x: fitted.minX, y: fitted.minY)
                }
                if let dragRect {
                    Rectangle()
                        .fill(Color.black.opacity(0.6))
                        .overlay(Rectangle().stroke(Color.white, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                        .frame(width: dragRect.width, height: dragRect.height)
                        .offset(x: dragRect.minX, y: dragRect.minY)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        guard model.canEditMarks else { return }
                        let start = dragStart ?? value.startLocation
                        dragStart = start
                        dragRect = CGRect(corner: start, value.location).intersection(fitted)
                    }
                    .onEnded { _ in
                        if let rect = dragRect, fitted.width > 0, fitted.height > 0 {
                            model.addMask(NormalizedRect(
                                x: (rect.minX - fitted.minX) / fitted.width, y: (rect.minY - fitted.minY) / fitted.height,
                                width: rect.width / fitted.width, height: rect.height / fitted.height))
                        }
                        dragStart = nil
                        dragRect = nil
                    }
            )
            .accessibilityIdentifier("recording-picture")
        }
    }

    /// Where the picture sits in the preview, keeping its aspect.
    private func fit(in size: CGSize) -> CGRect {
        let video = model.recording.manifest.video
        guard video.width > 0, video.height > 0, size.width > 0, size.height > 0 else { return .zero }
        let scale = min(size.width / Double(video.width), size.height / Double(video.height))
        let width = Double(video.width) * scale, height = Double(video.height) * scale
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let error = model.marksError {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Drag over the picture to hide an area on every frame of the export and its keyframes.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Picker("Mask", selection: $model.maskStyle) {
                    Text("Solid").tag(MaskStyle.solid)
                    Text("Pixelate").tag(MaskStyle.pixelate)
                }
                .pickerStyle(.segmented)
            }
            List {
                ForEach(model.marks) { timed in MarkRangeRow(model: model, timed: timed) }
            }
            .listStyle(.inset)
            if let message = model.message {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let progress = model.exportProgress {
                ProgressView(value: progress) { Text("Exporting…") }
            }
            HStack {
                if let exported = model.exported {
                    Button("Show Export") { NSWorkspace.shared.activateFileViewerSelecting([exported]) }
                }
                Spacer()
                Button("Export MP4") { Task { await model.export() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canExport)
            }
        }
        .padding()
    }
}

/// One mark: what it is, when it shows, and buttons to move its start or end to the scrubber or delete it.
private struct MarkRangeRow: View {
    let model: RecordingEditorModel
    let timed: TimedMark

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(MarkTool.title(for: timed.mark)).font(.headline)
                Spacer()
                Button(role: .destructive) { model.delete(timed.id) } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Delete")
            }
            Text(range).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            HStack {
                Button("Start here") { model.setRange(of: timed.id, start: model.time, end: timed.end) }
                Button("End here") { model.setRange(of: timed.id, start: min(timed.start, model.time), end: model.time) }
                Button("Whole") { model.setRange(of: timed.id, start: 0, end: nil) }
            }
            .controlSize(.small)
            .disabled(!model.canEditMarks)
        }
        .padding(.vertical, 2)
    }

    private var range: String {
        let from = String(format: "%.2f s", timed.start)
        let to = timed.end.map { String(format: "%.2f s", $0) } ?? "the end"
        return timed.start == 0 && timed.end == nil ? "Whole recording" : "From \(from) to \(to)"
    }
}

extension CGRect {
    /// The rectangle spanning two corners given in any order.
    init(corner a: CGPoint, _ b: CGPoint) {
        self.init(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
}
