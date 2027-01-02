import AppKit
import SwiftUI

/// The picked zoom, the crop and the pointer, the marks with when they show, the revisions of the edit, and Export.
struct StudioSidebar: View {
    @Bindable var model: RecordingEditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach([model.projectError, model.marksError].compactMap(\.self), id: \.self) { error in
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).fixedSize(
                    horizontal: false, vertical: true)
            }
            if let zoom = model.zoom {
                ZoomInspector(model: model, zoom: zoom)
            }
            PictureControls(model: model)
            CursorControls(model: model)
            List {
                Section("Marks") {
                    ForEach(model.marks) { timed in MarkRangeRow(model: model, timed: timed) }
                }
                Section("Revisions") {
                    ForEach((model.project?.revisions ?? []).reversed()) { revision in
                        RevisionRow(revision: revision, isCurrent: revision.number == model.project?.current)
                    }
                }
            }
            .listStyle(.inset)
            .accessibilityIdentifier("studio-sidebar")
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
                    .accessibilityIdentifier("export")
            }
        }
        .padding()
    }
}

/// Whether a drag on the picture hides an area or crops to it, with what each does.
private struct PictureControls: View {
    @Bindable var model: RecordingEditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Drag on the picture to", selection: $model.pictureDrag) {
                Text("Hide").tag(RecordingEditorModel.PictureDrag.hide)
                Text("Crop").tag(RecordingEditorModel.PictureDrag.crop)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("picture-drag")
            if model.pictureDrag == .crop {
                HStack {
                    Text("Drag over the paused picture to show only that part; it keeps the picture's shape.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("Remove Crop") { model.removeCrop() }
                        .disabled(model.edit.crop == nil || !model.canEditTimeline)
                        .accessibilityIdentifier("remove-crop")
                }
            } else if model.marksError == nil {
                Text("Drag over the paused picture to hide an area on every frame of the export and its keyframes.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Picker("Mask", selection: $model.maskStyle) {
                    Text("Solid").tag(MaskStyle.solid)
                    Text("Pixelate").tag(MaskStyle.pixelate)
                }
                .pickerStyle(.segmented)
            }
        }
    }
}

/// Whether Lucid draws the pointer, and whether it smooths its path.
private struct CursorControls: View {
    let model: RecordingEditorModel

    var body: some View {
        HStack {
            Toggle(
                "Show cursor",
                isOn: Binding(
                    get: { model.edit.cursor.shown },
                    set: { model.setCursor(CursorStyle(shown: $0, smoothed: model.edit.cursor.smoothed)) }))
            Toggle(
                "Smooth",
                isOn: Binding(
                    get: { model.edit.cursor.smoothed },
                    set: { model.setCursor(CursorStyle(shown: model.edit.cursor.shown, smoothed: $0)) })
            )
            .disabled(!model.edit.cursor.shown)
        }
        .disabled(model.cursorTrack == nil || !model.canEditTimeline)
        .help(model.cursorTrack == nil ? "This recording has no pointer track" : "Lucid draws the pointer itself")
        .accessibilityIdentifier("cursor-style")
    }
}

/// The picked zoom: its level, length, easing and whether it follows the cursor. Each change is a revision.
private struct ZoomInspector: View {
    let model: RecordingEditorModel
    let zoom: ZoomSegment
    /// The level while its slider is dragged; the zoom changes when the drag ends.
    @State private var level: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Zoom \(RecordingEditorModel.stamp(zoom.span.start))–\(RecordingEditorModel.stamp(zoom.span.end))")
                    .font(.headline).monospacedDigit()
                Spacer()
                Button(role: .destructive) {
                    model.deleteZoom()
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Delete Zoom")
                .accessibilityIdentifier("delete-zoom")
            }
            HStack {
                Text("Level").frame(width: 58, alignment: .leading)
                Slider(
                    value: Binding(get: { level ?? zoom.level }, set: { level = $0 }), in: ZoomSegment.levels,
                    step: 0.25
                ) { editing in
                    if !editing, let level {
                        model.setZoomLevel(level)
                        self.level = nil
                    }
                }
                .accessibilityIdentifier("zoom-level")
                Text(RecordingEditorModel.rateText(level ?? zoom.level)).monospacedDigit().frame(width: 38)
            }
            HStack {
                Text("Length").frame(width: 58, alignment: .leading)
                Stepper(
                    "\(RecordingEditorModel.stamp(zoom.span.length))",
                    onIncrement: { model.setZoomDuration(zoom.span.length + 0.5) },
                    onDecrement: { model.setZoomDuration(max(ZoomSegment.shortest, zoom.span.length - 0.5)) }
                )
                .monospacedDigit()
                .accessibilityIdentifier("zoom-length")
            }
            Picker("Easing", selection: Binding(get: { zoom.easing }, set: { model.setZoomEasing($0) })) {
                ForEach(ZoomEasing.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("zoom-easing")
            Toggle(
                "Follow cursor",
                isOn: Binding(get: { zoom.followsCursor }, set: { model.setZoomFollowsCursor($0) })
            )
            .disabled(model.cursorTrack == nil)
            .accessibilityIdentifier("zoom-follow")
            Text(
                zoom.followsCursor
                    ? "The zoom stays on the pointer as it moves."
                    : "Click the paused picture to zoom on another point."
            )
            .font(.caption).foregroundStyle(.secondary)
        }
        .disabled(!model.canEditTimeline)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.indigo.opacity(0.12)))
        .accessibilityIdentifier("zoom-inspector")
    }
}

/// One revision of the edit: its number, what changed and when.
private struct RevisionRow: View {
    let revision: StudioProject.Revision
    let isCurrent: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("\(revision.number)").monospacedDigit().foregroundStyle(.secondary).frame(
                width: 22, alignment: .trailing)
            VStack(alignment: .leading, spacing: 1) {
                Text(revision.change).fontWeight(isCurrent ? .semibold : .regular)
                Text(revision.made, format: .dateTime.hour().minute().second()).font(.caption2).foregroundStyle(
                    .secondary)
            }
            Spacer()
            if isCurrent {
                Image(systemName: "checkmark").foregroundStyle(Color.accentColor).accessibilityLabel("Current")
            }
        }
    }
}

/// One mark: what it is, when it shows in the recording, and buttons to move its start or end to the playhead or
/// delete it.
private struct MarkRangeRow: View {
    let model: RecordingEditorModel
    let timed: TimedMark

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(MarkTool.title(for: timed.mark)).font(.headline)
                Spacer()
                Button(role: .destructive) {
                    model.delete(timed.id)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Delete")
            }
            Text(range).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            HStack {
                Button("Start here") { model.setRange(of: timed.id, start: model.sourceTime, end: timed.end) }
                Button("End here") {
                    model.setRange(of: timed.id, start: min(timed.start, model.sourceTime), end: model.sourceTime)
                }
                Button("Whole") { model.setRange(of: timed.id, start: 0, end: nil) }
            }
            .controlSize(.small)
            .disabled(!model.canEditMarks)
        }
        .padding(.vertical, 2)
    }

    private var range: String {
        let from = RecordingEditorModel.stamp(timed.start)
        let to = timed.end.map(RecordingEditorModel.stamp) ?? "the end"
        return timed.start == 0 && timed.end == nil ? "Whole recording" : "From \(from) to \(to) of the recording"
    }
}
