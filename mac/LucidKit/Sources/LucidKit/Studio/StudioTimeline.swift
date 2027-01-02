import AppKit
import SwiftUI

/// The timeline, across the whole recording: a ruler, then one lane each for the screen, the camera, the sound and
/// the marks. Trimmed and cut parts stay in view, shaded, so the edit can be seen and undone; the yellow handles
/// move the trim, a drag selects a span and a click moves the playhead.
struct StudioTimeline: View {
    let model: RecordingEditorModel
    @State private var screen: [CGImage] = []
    @State private var camera: [CGImage] = []
    @State private var waveform: [Float] = []
    /// Set once each track has been read, so an empty strip says why.
    @State private var read = false
    @State private var dragFrom: Double?
    /// The trim handle being dragged and where it is now.
    @State private var trimDrag: (start: Bool, time: Double)?

    static let labelWidth = 74.0
    /// Room after the recording's end, so the end trim handle drawn there stays in view.
    static let trailingGutter = 12.0
    static let rulerHeight = 22.0

    var body: some View {
        GeometryReader { geometry in
            let laneWidth = max(1, geometry.size.width - Self.labelWidth - Self.trailingGutter)
            let laneHeight = (geometry.size.height - Self.rulerHeight) / 4
            let x = { (time: Double) in Self.labelWidth + time / max(model.duration, 0.01) * laneWidth }
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    ruler(width: laneWidth).frame(height: Self.rulerHeight)
                    lane("Screen", height: laneHeight) {
                        strip(screen, of: model.screenFile, missing: "No screen in a camera-only recording")
                    }
                    lane("Camera", height: laneHeight) {
                        strip(camera, of: model.cameraFile, missing: "No camera in this recording")
                    }
                    lane("Audio", height: laneHeight) { wave }
                    lane("Marks", height: laneHeight) { marks(width: laneWidth, height: laneHeight) }
                }
                .padding(.trailing, Self.trailingGutter)
                editShading(x: x, height: geometry.size.height)
                if let selection = model.selection {
                    Rectangle().fill(Color.accentColor.opacity(0.25))
                        .overlay(Rectangle().stroke(Color.accentColor, lineWidth: 1))
                        .frame(
                            width: max(1, x(selection.end) - x(selection.start)),
                            height: geometry.size.height - Self.rulerHeight
                        )
                        .offset(x: x(selection.start), y: Self.rulerHeight)
                        .allowsHitTesting(false)
                }
                Rectangle().fill(Color.red).frame(width: 2, height: geometry.size.height)
                    .offset(x: x(model.sourceTime) - 1)
                    .allowsHitTesting(false)
                trimHandle(start: true, x: x, height: geometry.size.height, laneWidth: laneWidth)
                trimHandle(start: false, x: x, height: geometry.size.height, laneWidth: laneWidth)
            }
            .contentShape(Rectangle())
            .gesture(scrub(laneWidth: laneWidth))
            .coordinateSpace(name: "timeline")
        }
        .background(Color(nsColor: .underPageBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("timeline")
        .task(id: model.recording.folder) { await loadStrips() }
    }

    private func loadStrips() async {
        let duration = model.duration
        if let video = model.screenFile {
            screen = await TrackStrips.thumbnails(of: video, duration: duration, count: 24)
        }
        if let camera = model.cameraFile {
            self.camera = await TrackStrips.thumbnails(of: camera, duration: duration, count: 24)
        }
        let audio =
            model.recording.manifest.audio.map { model.recording.folder.appending(path: $0.file) }
            ?? model.recording.video
        waveform = await TrackStrips.waveform(of: audio, duration: duration, buckets: 400)
        read = true
    }

    private func time(at x: Double, laneWidth: Double) -> Double {
        min(max(0, (x - Self.labelWidth) / laneWidth * model.duration), model.duration)
    }

    /// A click moves the playhead; a drag selects the span it covers.
    private func scrub(laneWidth: Double) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("timeline"))
            .onChanged { value in
                guard model.canEditTimeline, trimDrag == nil else { return }
                let from = dragFrom ?? time(at: value.startLocation.x, laneWidth: laneWidth)
                dragFrom = from
                let to = time(at: value.location.x, laneWidth: laneWidth)
                if abs(value.translation.width) > 3 {
                    model.selection = TimeSpan(start: min(from, to), end: max(from, to))
                }
            }
            .onEnded { value in
                defer { dragFrom = nil }
                guard trimDrag == nil else { return }
                if abs(value.translation.width) <= 3 {
                    model.selection = nil
                    model.seek(source: time(at: value.location.x, laneWidth: laneWidth))
                }
            }
    }

    private func ruler(width: Double) -> some View {
        let step = Self.tickStep(duration: model.duration, width: width)
        return HStack(spacing: 0) {
            Color.clear.frame(width: Self.labelWidth)
            Canvas { context, size in
                var tick = 0.0
                while tick <= model.duration {
                    let x = tick / max(model.duration, 0.01) * size.width
                    context.fill(Path(CGRect(x: x, y: size.height - 6, width: 1, height: 6)), with: .color(.secondary))
                    context.draw(
                        Text(RecordingControlsView.clock(tick)).font(.caption2).foregroundStyle(.secondary),
                        at: CGPoint(x: x + 3, y: size.height / 2 - 2), anchor: .leading)
                    tick += step
                }
            }
        }
    }

    /// Seconds between ruler ticks, so labels sit about 80 points apart.
    static func tickStep(duration: Double, width: Double) -> Double {
        let wanted = duration / max(1, width / 80)
        return [0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600].first { $0 >= wanted } ?? 1200
    }

    private func lane<Content: View>(_ title: String, height: Double, @ViewBuilder content: () -> Content) -> some View
    {
        HStack(spacing: 0) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .frame(width: Self.labelWidth, alignment: .leading).padding(.leading, 8)
            content().frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
        }
        .frame(height: height)
        .overlay(alignment: .bottom) { Divider() }
    }

    /// Pictures of the video at `url`; when there are none, whether the recording has no such video, is still
    /// being read or could not be read.
    private func strip(_ images: [CGImage], of url: URL?, missing: String) -> some View {
        let empty =
            url.map { read ? "Lucid could not read \($0.lastPathComponent)" : "Reading \($0.lastPathComponent)…" }
            ?? missing
        return Group {
            if images.isEmpty {
                Text(empty).font(.caption).foregroundStyle(.tertiary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    ForEach(images.indices, id: \.self) { index in
                        Image(decorative: images[index], scale: 1).resizable().aspectRatio(contentMode: .fill)
                            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity).clipped()
                    }
                }
                .padding(.vertical, 3)
            }
        }
    }

    private var wave: some View {
        Canvas { context, size in
            guard !waveform.isEmpty else { return }
            let width = size.width / Double(waveform.count)
            for (index, peak) in waveform.enumerated() {
                let height = max(1, Double(peak) * (size.height - 6))
                context.fill(
                    Path(
                        CGRect(
                            x: Double(index) * width, y: (size.height - height) / 2, width: max(1, width - 0.5),
                            height: height)),
                    with: .color(.teal))
            }
        }
        .overlay {
            if waveform.isEmpty {
                Text(read ? "No sound" : "Reading the sound…").font(.caption).foregroundStyle(.tertiary)
            }
        }
    }

    /// Each mark as a bar over the recording time it shows, stacked so none hides another.
    private func marks(width: Double, height: Double) -> some View {
        let rows = Self.rows(for: model.marks, duration: model.duration)
        let rowHeight = max(6, min(14, (height - 6) / Double(max(1, rows.count))))
        return ZStack(alignment: .topLeading) {
            ForEach(rows.indices, id: \.self) { row in
                ForEach(rows[row]) { timed in
                    let start = timed.start / max(model.duration, 0.01) * width
                    let end = (timed.end ?? model.duration) / max(model.duration, 0.01) * width
                    RoundedRectangle(cornerRadius: 3)
                        .fill(timed.mark.kind == .mask ? Color.gray : Color(cgColor: timed.mark.color.cgColor))
                        .frame(width: max(3, end - start), height: rowHeight - 2)
                        .offset(x: start, y: 3 + Double(row) * rowHeight)
                        .help(
                            "\(MarkTool.title(for: timed.mark)) \(RecordingEditorModel.stamp(timed.start))–\(timed.end.map(RecordingEditorModel.stamp) ?? "end")"
                        )
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// Marks placed in rows so no two in a row overlap, in the order they were made.
    static func rows(for marks: [TimedMark], duration: Double) -> [[TimedMark]] {
        var rows: [[TimedMark]] = []
        for mark in marks {
            let end = mark.end ?? duration
            if let index = rows.firstIndex(where: {
                $0.allSatisfy { ($0.end ?? duration) <= mark.start || $0.start >= end }
            }) {
                rows[index].append(mark)
            } else {
                rows.append([mark])
            }
        }
        return rows
    }

    /// Trimmed parts darkened, cuts striped with a button to put them back, sped-up sections labelled.
    private func editShading(x: @escaping (Double) -> Double, height: Double) -> some View {
        let edit = model.edit
        let top = Self.rulerHeight, laneHeight = height - Self.rulerHeight
        let trimStart = trimDrag.flatMap { $0.start ? $0.time : nil } ?? edit.trimStart
        let trimEnd = trimDrag.flatMap { $0.start ? nil : $0.time } ?? edit.trimEnd(in: model.duration)
        return ZStack(alignment: .topLeading) {
            Rectangle().fill(Color.black.opacity(0.55))
                .frame(width: max(0, x(trimStart) - Self.labelWidth), height: laneHeight)
                .offset(x: Self.labelWidth, y: top)
                .allowsHitTesting(false)
            Rectangle().fill(Color.black.opacity(0.55))
                .frame(width: max(0, x(model.duration) - x(trimEnd)), height: laneHeight)
                .offset(x: x(trimEnd), y: top)
                .allowsHitTesting(false)
            ForEach(edit.speeds.indices, id: \.self) { index in
                let speed = edit.speeds[index]
                Rectangle().fill(Color.orange.opacity(0.22))
                    .overlay(Rectangle().stroke(Color.orange, lineWidth: 1))
                    .frame(width: max(2, x(speed.span.end) - x(speed.span.start)), height: laneHeight)
                    .offset(x: x(speed.span.start), y: top)
                    .allowsHitTesting(false)
                Button(RecordingEditorModel.rateText(speed.rate)) { model.restoreSpeed(at: index) }
                    .buttonStyle(.borderedProminent).tint(.orange).controlSize(.mini)
                    .help("Back to normal speed")
                    .offset(x: x(speed.span.start) + 2, y: 2)
                    .disabled(!model.canEditTimeline)
                    .accessibilityIdentifier("speed-\(index)")
            }
            ForEach(edit.cuts.indices, id: \.self) { index in
                let cut = edit.cuts[index]
                Stripes().fill(Color.red.opacity(0.45))
                    .background(Color.black.opacity(0.45))
                    .frame(width: max(2, x(cut.end) - x(cut.start)), height: laneHeight)
                    .offset(x: x(cut.start), y: top)
                    .allowsHitTesting(false)
                Button("Cut ↺") { model.restoreCut(at: index) }
                    .buttonStyle(.borderedProminent).tint(.red).controlSize(.mini)
                    .help("Put this part back")
                    .offset(x: x(cut.start) + 2, y: 2)
                    .disabled(!model.canEditTimeline)
                    .accessibilityIdentifier("cut-\(index)")
            }
        }
    }

    /// A yellow handle at one end of the trim, dragged to move it; the trim changes when the drag ends.
    private func trimHandle(start: Bool, x: @escaping (Double) -> Double, height: Double, laneWidth: Double)
        -> some View
    {
        let edit = model.edit
        let time =
            trimDrag.flatMap { $0.start == start ? $0.time : nil }
            ?? (start ? edit.trimStart : edit.trimEnd(in: model.duration))
        return UnevenRoundedRectangle(
            topLeadingRadius: start ? 4 : 0, bottomLeadingRadius: start ? 4 : 0, bottomTrailingRadius: start ? 0 : 4,
            topTrailingRadius: start ? 0 : 4
        )
        .fill(Color.yellow)
        .overlay(
            Image(systemName: "chevron.compact.\(start ? "left" : "right")").font(.caption.bold()).foregroundStyle(
                .black)
        )
        .frame(width: 10, height: height - Self.rulerHeight)
        .offset(x: x(time) - (start ? 10 : 0), y: Self.rulerHeight)
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named("timeline"))
                .onChanged { value in
                    guard model.canEditTimeline else { return }
                    trimDrag = (start, self.time(at: value.location.x, laneWidth: laneWidth))
                }
                .onEnded { _ in
                    if let drag = trimDrag {
                        drag.start ? model.setTrim(start: drag.time) : model.setTrim(end: drag.time)
                    }
                    trimDrag = nil
                }
        )
        .help(start ? "Drag to trim the start" : "Drag to trim the end")
        .accessibilityIdentifier(start ? "trim-start-handle" : "trim-end-handle")
    }
}

/// Diagonal stripes, drawn over a cut part.
private struct Stripes: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        var x = rect.minX - rect.height
        while x < rect.maxX {
            path.move(to: CGPoint(x: x, y: rect.maxY))
            path.addLine(to: CGPoint(x: x + 4, y: rect.maxY))
            path.addLine(to: CGPoint(x: x + 4 + rect.height, y: rect.minY))
            path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            path.closeSubpath()
            x += 10
        }
        return path.intersection(Path(rect))
    }
}
