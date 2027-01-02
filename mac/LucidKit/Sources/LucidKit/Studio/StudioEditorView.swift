import AppKit
import AVFoundation
import SwiftUI

/// The studio: the edited recording playing above a timeline of its screen, camera, sound and marks, the edit
/// buttons, and a sidebar with the marks, the revisions and Export.
public struct RecordingEditorView: View {
    @Bindable var model: RecordingEditorModel

    public init(model: RecordingEditorModel) {
        self.model = model
    }

    public var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 8) {
                StudioPicture(model: model)
                transport
                StudioTimeline(model: model)
                    .frame(height: 290)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            StudioSidebar(model: model).frame(width: 300)
        }
        .frame(minWidth: 1100, minHeight: 720)
    }

    /// The buttons that change the edit; off while the project cannot be read, Cut and Speed Up also without a
    /// selection.
    @ViewBuilder private var editButtons: some View {
        Button("Trim In") { model.trimStartHere() }
            .fixedSize()
            .keyboardShortcut("[", modifiers: [])
            .disabled(!model.canEditTimeline)
            .help("Start the video at the playhead ([)")
            .accessibilityIdentifier("trim-in")
        Button("Trim Out") { model.trimEndHere() }
            .fixedSize()
            .keyboardShortcut("]", modifiers: [])
            .disabled(!model.canEditTimeline)
            .help("End the video at the playhead (])")
            .accessibilityIdentifier("trim-out")
        Button {
            model.cutSelection()
        } label: {
            Label("Cut", systemImage: "scissors")
        }
        .fixedSize()
        .keyboardShortcut(.delete, modifiers: [])
        .disabled(model.selection == nil || !model.canEditTimeline)
        .help("Remove the selected part (Delete)")
        .accessibilityIdentifier("cut")
        Menu {
            ForEach([1.5, 2, 4, 8], id: \.self) { rate in
                Button("Speed Up \(RecordingEditorModel.rateText(rate))") { model.speedSelection(rate) }
            }
        } label: {
            Label("Speed Up", systemImage: "hare")
        } primaryAction: {
            model.speedSelection(2)
        }
        .fixedSize()
        .disabled(model.selection == nil || !model.canEditTimeline)
        .help("Play the selected part 2× faster; more speeds in the menu")
        .accessibilityIdentifier("speed")
        Button {
            model.zoomSelection()
        } label: {
            Label("Zoom", systemImage: "plus.magnifyingglass")
        }
        .fixedSize()
        .disabled(model.selection == nil || !model.canEditTimeline)
        .help("Zoom in on the selected part")
        .accessibilityIdentifier("zoom")
        Button {
            model.proposeZooms()
        } label: {
            Label("Auto Zoom", systemImage: "wand.and.stars")
        }
        .fixedSize()
        .disabled(model.cursorTrack == nil || !model.canEditTimeline)
        .help("Propose a zoom on each group of clicks and each stretch of typing, in place of the zooms there are")
        .accessibilityIdentifier("auto-zoom")
    }

    private var transport: some View {
        HStack(spacing: 10) {
            Button {
                model.togglePlay()
            } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").frame(width: 18)
            }
            .keyboardShortcut(.space, modifiers: [])
            .accessibilityIdentifier("play")
            .help("Play or pause (Space)")
            Text(
                "\(RecordingEditorModel.stamp(model.outputTime)) / \(RecordingEditorModel.stamp(model.map.outputDuration))"
            )
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
            .accessibilityIdentifier("output-time")
            Button("") { model.step(by: -1) }.keyboardShortcut(.leftArrow, modifiers: []).hidden().frame(width: 0)
            Button("") { model.step(by: 1) }.keyboardShortcut(.rightArrow, modifiers: []).hidden().frame(width: 0)
            Divider().frame(height: 18)
            Button {
                model.undo()
            } label: {
                Label("Undo", systemImage: "arrow.uturn.backward")
            }
            .labelStyle(.iconOnly)
            .help("Undo (⌘Z)")
            .keyboardShortcut("z", modifiers: .command)
            .disabled(!model.canUndo)
            .accessibilityIdentifier("undo")
            Button {
                model.redo()
            } label: {
                Label("Redo", systemImage: "arrow.uturn.forward")
            }
            .labelStyle(.iconOnly)
            .help("Redo (⇧⌘Z)")
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(!model.canRedo)
            .accessibilityIdentifier("redo")
            Divider().frame(height: 18)
            editButtons
            Spacer()
            Text(
                model.selection.map {
                    "Selected \(RecordingEditorModel.stamp($0.start))–\(RecordingEditorModel.stamp($0.end))"
                }
                    ?? "Drag across the timeline to select"
            )
            .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            .lineLimit(2)
            .multilineTextAlignment(.trailing)
        }
        .controlSize(.regular)
    }
}

/// The player: the edited recording with its marks, where dragging while paused hides or crops to an area, and a
/// click while a zoom is picked zooms it on the point clicked.
private struct StudioPicture: View {
    let model: RecordingEditorModel
    @State private var dragStart: CGPoint?
    @State private var dragRect: CGRect?

    var body: some View {
        GeometryReader { geometry in
            let fitted = fit(in: geometry.size)
            ZStack(alignment: .topLeading) {
                PlayerLayerView(player: model.player).background(Color.black.opacity(0.85))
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
                        guard model.pictureDrag == .crop ? model.canEditTimeline : model.canEditMarks, !model.isPlaying
                        else { return }
                        let start = dragStart ?? value.startLocation
                        dragStart = start
                        dragRect = CGRect(corner: start, value.location).intersection(fitted)
                    }
                    .onEnded { _ in
                        if let rect = dragRect, fitted.width > 0, fitted.height > 0 {
                            let shown = NormalizedRect(
                                x: (rect.minX - fitted.minX) / fitted.width,
                                y: (rect.minY - fitted.minY) / fitted.height,
                                width: rect.width / fitted.width, height: rect.height / fitted.height)
                            switch model.pictureDrag {
                            case .hide: model.addMask(output: shown)
                            case .crop: model.crop(output: shown)
                            }
                        }
                        dragStart = nil
                        dragRect = nil
                    }
            )
            .simultaneousGesture(
                SpatialTapGesture().onEnded { tap in
                    guard model.zoom != nil, !model.isPlaying, fitted.contains(tap.location) else { return }
                    model.setZoomFocus(
                        output: NormalizedPoint(
                            x: (tap.location.x - fitted.minX) / fitted.width,
                            y: (tap.location.y - fitted.minY) / fitted.height))
                }
            )
            .accessibilityIdentifier("studio-player")
        }
    }

    /// Where the screen picture sits in the player: the canvas fitted in the view keeping its aspect, as the player
    /// layer draws it, and the picture's place on it.
    private func fit(in size: CGSize) -> CGRect {
        let canvas = model.previewCanvas
        guard canvas.size.width > 0, canvas.size.height > 0, size.width > 0, size.height > 0 else { return .zero }
        let scale = min(size.width / Double(canvas.size.width), size.height / Double(canvas.size.height))
        let left = (size.width - Double(canvas.size.width) * scale) / 2
        let top = (size.height - Double(canvas.size.height) * scale) / 2
        return CGRect(
            x: left + canvas.picture.minX * scale, y: top + canvas.picture.minY * scale,
            width: canvas.picture.width * scale, height: canvas.picture.height * scale)
    }
}

/// An AVPlayerLayer filling the view, with the picture fitted inside it.
private struct PlayerLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view.layer as? AVPlayerLayer)?.player = player
    }
}
