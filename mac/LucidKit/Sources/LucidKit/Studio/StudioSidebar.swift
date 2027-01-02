import AppKit
import SwiftUI

/// The marks with when they show, the revisions of the edit, and Export.
struct StudioSidebar: View {
    @Bindable var model: RecordingEditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach([model.projectError, model.marksError].compactMap(\.self), id: \.self) { error in
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).fixedSize(
                    horizontal: false, vertical: true)
            }
            if model.marksError == nil {
                Text("Drag over the paused picture to hide an area on every frame of the export and its keyframes.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Picker("Mask", selection: $model.maskStyle) {
                    Text("Solid").tag(MaskStyle.solid)
                    Text("Pixelate").tag(MaskStyle.pixelate)
                }
                .pickerStyle(.segmented)
            }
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
