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
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    PictureControls(model: model)
                    CursorControls(model: model)
                    if model.cameraLayout != nil {
                        CameraControls(model: model)
                    }
                    FrameControls(model: model)
                }
            }
            .frame(maxHeight: 330)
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
            ExportControls(model: model)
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

/// The camera recorded beside the screen: shown or not, as a bubble or a side panel, its shape, size and corner, and
/// hiding it over the selected part.
private struct CameraControls: View {
    let model: RecordingEditorModel
    /// The size while its slider is dragged; the layout changes when the drag ends.
    @State private var size: Double?

    var body: some View {
        if let layout = model.cameraLayout {
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Show camera", isOn: Binding(get: { layout.shown }, set: { model.setCameraShown($0) }))
                    .font(.headline)
                    .accessibilityIdentifier("camera-shown")
                Picker(
                    "Layout", selection: Binding(get: { layout.placement }, set: { model.setCameraPlacement($0) })
                ) {
                    ForEach(CameraLayout.Placement.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("camera-placement")
                if layout.placement == .bubble {
                    Picker("Shape", selection: Binding(get: { layout.shape }, set: { model.setCameraShape($0) })) {
                        ForEach(CameraLayout.Shape.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("camera-shape")
                }
                HStack {
                    Text("Size").frame(width: 58, alignment: .leading)
                    Slider(
                        value: Binding(get: { size ?? layout.size }, set: { size = $0 }), in: CameraLayout.sizes,
                        step: 0.01
                    ) { editing in
                        if !editing, let size {
                            model.setCameraSize(size)
                            self.size = nil
                        }
                    }
                    .accessibilityIdentifier("camera-size")
                    Text("\(Int(((size ?? layout.size) * 100).rounded()))%").monospacedDigit().frame(width: 38)
                }
                Picker(
                    layout.placement == .bubble ? "Corner" : "Side",
                    // A side panel takes its corner's side, so a top corner shows as Left or Right too.
                    selection: Binding(
                        get: {
                            layout.placement == .bubble
                                ? layout.corner : layout.corner.isLeft ? .bottomLeft : .bottomRight
                        }, set: { model.setCameraCorner($0) })
                ) {
                    if layout.placement == .bubble {
                        ForEach(CameraLayout.Corner.allCases, id: \.self) { Text($0.title).tag($0) }
                    } else {
                        Text("Left").tag(CameraLayout.Corner.bottomLeft)
                        Text("Right").tag(CameraLayout.Corner.bottomRight)
                    }
                }
                .accessibilityIdentifier("camera-corner")
                HStack {
                    Button("Hide in Selection") { model.hideCameraInSelection() }
                        .accessibilityIdentifier("camera-hide-selection")
                    Button("Show in Selection") { model.showCameraInSelection() }
                        .accessibilityIdentifier("camera-show-selection")
                }
                .controlSize(.small)
                .disabled(model.selection == nil)
                Text(
                    model.selection == nil
                        ? "Select a part of the timeline to hide or show the camera there."
                        : "Hides or shows the camera over the selected part only."
                )
                .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(!model.canEditTimeline)
            .accessibilityIdentifier("camera-controls")
        }
    }
}

/// What the picture sits on: a background from the still editor's presets, padding, corners, shadow and the canvas
/// shape.
private struct FrameControls: View {
    let model: RecordingEditorModel
    @State private var padding: Double?
    @State private var corners: Double?
    @State private var shadow: Double?

    var body: some View {
        let style = model.edit.frame
        VStack(alignment: .leading, spacing: 6) {
            Toggle(
                "Background",
                isOn: Binding(
                    get: { style != nil },
                    set: {
                        model.setFrame(
                            $0 ? .standard : nil, change: $0 ? "Added a background" : "Removed the background")
                    }
                )
            )
            .font(.headline)
            .accessibilityIdentifier("frame-shown")
            if let style {
                // The screenshot editor's own swatches, so a video sits on the same backgrounds as a still.
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(44), spacing: 8), count: 5), spacing: 8) {
                    ForEach(FrameStyle.backgrounds, id: \.self) { background in
                        BackgroundSwatch(background: background, selected: background == style.background) {
                            model.changeFrame("\(background.title) background") { $0.background = background }
                        }
                    }
                }
                slider("Padding", value: $padding, current: style.padding, in: FrameStyle.paddings, id: "frame-padding")
                {
                    value in model.changeFrame("Padding \(Int((value * 100).rounded()))%") { $0.padding = value }
                }
                slider(
                    "Corners", value: $corners, current: style.cornerRadius, in: StillStyle.cornerRadiusRange,
                    id: "frame-corners"
                ) {
                    value in model.changeFrame("Corners \(Int(value.rounded())) pt") { $0.cornerRadius = value }
                }
                slider("Shadow", value: $shadow, current: style.shadow, in: StillStyle.shadowRange, id: "frame-shadow")
                {
                    value in model.changeFrame("Shadow \(Int((value * 100).rounded()))%") { $0.shadow = value }
                }
                Picker(
                    "Shape",
                    selection: Binding(
                        get: { style.aspect },
                        set: { aspect in
                            model.changeFrame("Shape \(aspect.title)") { $0.aspect = aspect }
                        })
                ) {
                    ForEach(FrameStyle.aspects, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("frame-aspect")
            }
        }
        .disabled(!model.canEditTimeline)
        .accessibilityIdentifier("frame-controls")
    }

    private func slider(
        _ title: String, value: Binding<Double?>, current: Double, in range: ClosedRange<Double>, id: String,
        commit: @escaping (Double) -> Void
    ) -> some View {
        HStack {
            Text(title).frame(width: 58, alignment: .leading)
            Slider(value: Binding(get: { value.wrappedValue ?? current }, set: { value.wrappedValue = $0 }), in: range)
            {
                editing in
                if !editing, let chosen = value.wrappedValue {
                    commit(chosen)
                    value.wrappedValue = nil
                }
            }
            .accessibilityIdentifier(id)
        }
    }
}

/// The export's size and frame rate, its progress with Cancel while it runs, and Show Export once it is done.
private struct ExportControls: View {
    @Bindable var model: RecordingEditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Size", selection: $model.exportSettings.resolution) {
                    ForEach(ExportSettings.Resolution.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("export-resolution")
                Picker("", selection: $model.exportSettings.frameRate) {
                    ForEach(ExportSettings.frameRates, id: \.self) { Text("\($0) fps").tag(Int?.some($0)) }
                }
                .labelsHidden()
                .frame(width: 90)
                .accessibilityIdentifier("export-frame-rate")
            }
            .disabled(model.exportProgress != nil)
            Text(sizeText).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            if let progress = model.exportProgress {
                HStack {
                    ProgressView(value: progress) {
                        Text("Exporting… \(Int((progress * 100).rounded(.down)))%").monospacedDigit()
                    }
                    .accessibilityIdentifier("export-progress")
                    Button("Cancel") { model.cancelExport() }
                        .accessibilityIdentifier("export-cancel")
                }
            }
            HStack {
                if let exported = model.exported {
                    Button("Show Export") { NSWorkspace.shared.activateFileViewerSelecting([exported]) }
                        .accessibilityIdentifier("show-export")
                }
                Spacer()
                Button("Export MP4") { Task { await model.export() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canExport)
                    .accessibilityIdentifier("export")
            }
        }
    }

    /// The export's pixel size and frame rate, as it will be written.
    private var sizeText: String {
        let video = model.recording.manifest.video
        let canvas = StudioCanvas(
            picture: PixelSize(width: video.width, height: video.height), style: model.edit.frame,
            camera: model.cameraLayout, resolution: model.exportSettings.resolution)
        let files = model.recording.manifest.audio == nil ? "" : "audio.m4a, "
        return
            "\(canvas.size.width) × \(canvas.size.height), \(model.exportSettings.frameRate ?? video.frameRate) fps, with \(files)keyframes.webp and annotations.json"
    }
}
