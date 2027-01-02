import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI

/// The New Recording window: what to record, with which sound, then Record.
public struct NewRecordingView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    let controller: RecordingController
    @State private var kind = RecordingTarget.Kind.display
    @State private var displays: [SCDisplay] = []
    @State private var windows: [SCWindow] = []
    @State private var displayID: CGDirectDisplayID?
    @State private var windowID: CGWindowID?
    @State private var region: CGRect?
    @State private var settings = RecordingSettings()
    @State private var cameras: [CameraDevice] = []
    @State private var loadError: String?

    public init(controller: RecordingController) {
        self.controller = controller
        // Without Screen Recording permission only the camera can record, so open there rather
        // than on a screen source whose first read would raise the permission prompt or error.
        _kind = State(initialValue: CGPreflightScreenCaptureAccess() ? .display : .camera)
    }

    public var body: some View {
        Form {
            Section {
                Picker("Record", selection: $kind) {
                    ForEach(RecordingTarget.Kind.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                switch kind {
                case .display:
                    displayPicker
                case .window:
                    Picker("Window", selection: $windowID) {
                        Text("Choose a window").tag(CGWindowID?.none)
                        ForEach(windows, id: \.windowID) { window in
                            Text(ResolvedTarget.windowName(window)).tag(Optional(window.windowID))
                        }
                    }
                case .camera:
                    cameraPicker("Camera")
                case .region:
                    displayPicker
                    LabeledContent("Area") {
                        HStack {
                            Text(region.map { "\(Int($0.width)) × \(Int($0.height)) points" } ?? "None yet")
                                .foregroundStyle(.secondary)
                            Button(region == nil ? "Select Area…" : "Change…") { Task { await selectRegion() } }
                        }
                    }
                }
            }
            Section {
                if kind != .camera {
                    Toggle("System audio", isOn: $settings.systemAudio)
                }
                Toggle("Microphone", isOn: $settings.microphone)
                if kind != .camera {
                    Picker("Frame rate", selection: $settings.frameRate) {
                        Text("30 fps").tag(30)
                        Text("60 fps").tag(60)
                    }
                    Toggle("Camera", isOn: $settings.camera)
                    if settings.camera { cameraPicker("Camera device") }
                }
            }
            if kind != .camera { redactSection }
            if let message = (kind == .camera ? nil : loadError) ?? failureMessage {
                Section {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Section {
                HStack {
                    Text("Recordings save to your library on this Mac.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Record") { record() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(
                            target == nil || (settings.camera && kind != .camera && cameras.isEmpty)
                                || controller.phase.isBusy)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        // A camera recording needs no Screen Recording permission, so the screen's windows and
        // displays are read only while a screen source is picked.
        .task(id: kind) {
            loadCameras()
            if kind != .camera { await load() }
        }
        .onAppear { NSApp.activate() }
    }

    /// Areas hidden on every exported frame, chosen before recording.
    private var redactSection: some View {
        Section {
            LabeledContent("Redact") {
                HStack {
                    Text(redactionSummary).foregroundStyle(.secondary)
                    Button(settings.redactions.isEmpty ? "Choose Areas…" : "Change…") {
                        Task { await selectRedactions() }
                    }
                    .disabled(redactionScreen == nil)
                }
            }
        } footer: {
            Text(
                "Hidden on every frame of the export and its keyframes. While recording, press \(RecordingController.drawShortcut.description) to draw on the screen."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
    }

    private func cameraPicker(_ title: String) -> some View {
        Picker(title, selection: $settings.cameraID) {
            if cameras.isEmpty { Text("No camera connected").tag(String?.none) }
            ForEach(cameras) { camera in
                Text(camera.name).tag(Optional(camera.id))
            }
        }
    }

    private func loadCameras() {
        cameras = CameraDevice.connected()
        if !cameras.contains(where: { $0.id == settings.cameraID }) {
            settings.cameraID = cameras.first { $0.id == CameraDevice.defaultID }?.id ?? cameras.first?.id
        }
    }

    private var displayPicker: some View {
        Picker("Display", selection: $displayID) {
            ForEach(displays, id: \.displayID) { display in
                Text("\(ResolvedTarget.displayName(display)) (\(display.width) × \(display.height))")
                    .tag(Optional(display.displayID))
            }
        }
    }

    private var failureMessage: String? {
        if case .failed(let message) = controller.phase { return message }
        return nil
    }

    private var target: RecordingTarget? {
        switch kind {
        case .display: displayID.map(RecordingTarget.display)
        case .window: windowID.map(RecordingTarget.window)
        case .region: displayID.flatMap { id in region.map { .region(id, $0) } }
        case .camera: cameras.isEmpty ? nil : .camera
        }
    }

    private func load() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            displays = content.displays
            windows = content.windows.filter { window in
                window.windowLayer == 0 && window.frame.width > 40 && window.frame.height > 40
                    && window.owningApplication?.processID != getpid()
            }
            let main = NSScreen.main?.displayID
            displayID = displayID ?? displays.first { $0.displayID == main }?.displayID ?? displays.first?.displayID
            loadError = nil
        } catch {
            loadError = RecordingController.message(for: error)
        }
    }

    private var redactionSummary: String {
        switch settings.redactions.count {
        case 0: "Nothing"
        case 1: "1 area"
        case let count: "\(count) areas"
        }
    }

    /// The screen the picked source is on, where areas to redact are chosen.
    private var redactionScreen: NSScreen? {
        switch kind {
        case .display, .region: return NSScreen.screens.first { $0.displayID == displayID }
        case .window:
            guard let frame = windows.first(where: { $0.windowID == windowID })?.frame else { return nil }
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            let centre = CGPoint(x: frame.midX, y: top - frame.midY)
            return NSScreen.screens.first { $0.frame.contains(centre) } ?? NSScreen.main
        case .camera: return nil
        }
    }

    private func selectRedactions() async {
        guard let screen = redactionScreen else { return }
        if let areas = await RedactionSelector.select(on: screen, keeping: settings.redactions) {
            settings.redactions = areas
        }
        NSApp.activate()
    }

    private func selectRegion() async {
        guard let screen = NSScreen.screens.first(where: { $0.displayID == displayID }) else { return }
        if let rect = await RegionSelector.select(on: screen) { region = rect }
        NSApp.activate()
    }

    private func record() {
        guard let target else { return }
        // start() moves a finished or failed recording straight to preparing. Passing through idle
        // would let the controls window of the last recording close the one opened here.
        dismissWindow()
        openWindow(id: SceneID.recordingControls)
        var settings = settings
        if kind == .camera {
            settings.camera = false
            settings.redactions = []
        }
        Task { await controller.start(target, settings: settings) }
    }
}

/// The recording controls: the countdown, then elapsed time with pause and stop. Lucid's own
/// windows are left out of every recording, so these never show in the video.
public struct RecordingControlsView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    let controller: RecordingController

    public init(controller: RecordingController) {
        self.controller = controller
    }

    public var body: some View {
        HStack(spacing: 14) {
            switch controller.phase {
            case .countdown(let second):
                Text("\(second)")
                    .font(.system(size: 44, weight: .bold, design: .rounded).monospacedDigit())
                    .contentTransition(.numericText(countsDown: true))
                    .frame(minWidth: 60)
                    .accessibilityLabel("Recording starts in \(second)")
                Button("Cancel") { Task { await controller.stop() } }
            case .recording, .paused:
                Circle()
                    .fill(controller.phase == .paused ? Color.orange : Color.red)
                    .frame(width: 12, height: 12)
                // Pausing changes colours and the button's words, never the layout, so Resume
                // sits exactly where Pause was clicked.
                Text(Self.clock(controller.elapsed))
                    .font(.system(size: 20, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(controller.phase == .paused ? Color.orange : Color.primary)
                    .accessibilityIdentifier("elapsed")
                    .accessibilityValue(controller.phase == .paused ? "Paused" : "Recording")
                Button {
                    controller.togglePause()
                } label: {
                    Label(
                        controller.phase == .paused ? "Resume" : "Pause",
                        systemImage: controller.phase == .paused ? "play.fill" : "pause.fill"
                    )
                    .frame(minWidth: 72)
                }
                if controller.canDraw {
                    Button {
                        controller.toggleDrawing()
                    } label: {
                        Label(
                            controller.isDrawing ? "Done" : "Draw",
                            systemImage: controller.isDrawing ? "checkmark" : "pencil.tip"
                        )
                        .frame(minWidth: 64)
                    }
                    .help("Draw on the screen (\(RecordingController.drawShortcut.description))")
                    if controller.isDrawing { DrawingTools(controller: controller) }
                }
                Button {
                    Task { await controller.stop() }
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .keyboardShortcut(".", modifiers: .command)
            case .preparing:
                ProgressView().controlSize(.small)
                Text("Getting ready…")
            case .saving:
                ProgressView().controlSize(.small)
                Text("Saving…")
            case .idle, .finished, .failed:
                EmptyView()
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .padding(8)
        .fixedSize()
        .background(WindowPlacer(displayID: controller.displayID))
        .onChange(of: controller.phase) { _, phase in
            switch phase {
            case .finished:
                dismissWindow()
                controller.showLibrary()
            case .failed:
                dismissWindow()
                NSApp.activate()
                openWindow(id: SceneID.newRecording)
            case .idle:
                dismissWindow()
            default:
                break
            }
        }
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let whole = Int(seconds)
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }
}

/// The drawing tools and colours, shown in the controls while the overlay is on.
private struct DrawingTools: View {
    @Bindable var controller: RecordingController

    var body: some View {
        Picker("Tool", selection: $controller.drawTool) {
            ForEach(MarkTool.live) { tool in
                Image(systemName: tool.systemImage).help(tool.title).tag(tool)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        HStack(spacing: 4) {
            ForEach(Array(MarkPalette.colors.prefix(5).enumerated()), id: \.offset) { index, color in
                Button {
                    controller.drawColor = color
                } label: {
                    Circle()
                        .fill(Color(cgColor: color.cgColor))
                        .frame(width: 16, height: 16)
                        .overlay(Circle().stroke(Color.primary, lineWidth: controller.drawColor == color ? 2 : 0))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(MarkPalette.names[index])
            }
        }
        if let failure = controller.marksFailure {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help(failure)
        }
    }
}

/// Keeps the controls window at the top centre of the recorded display, above other windows.
private struct WindowPlacer: NSViewRepresentable {
    let displayID: CGDirectDisplayID?

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.level = .floating
            window.collectionBehavior.insert([.canJoinAllSpaces, .fullScreenAuxiliary])
            let screen = NSScreen.screens.first { $0.displayID == displayID } ?? NSScreen.main
            guard let area = screen?.visibleFrame else { return }
            let size = window.frame.size
            window.setFrameOrigin(CGPoint(x: area.midX - size.width / 2, y: area.maxY - size.height - 12))
        }
    }
}

/// One recording in the library.
struct RecordingRow: View {
    let recording: LibraryRecording
    /// Opens the recording to redact and export it.
    let edit: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: recording.manifest.target.kind == .camera ? "video" : "film")
                .font(.title2)
                .foregroundStyle(.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(recording.folder.lastPathComponent).font(.headline)
                Text(summary).foregroundStyle(.secondary).font(.subheadline)
            }
            Spacer()
            Button("Play") { NSWorkspace.shared.open(recording.video) }
            Button("Open in Studio…", action: edit)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([recording.video]) }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recording-\(recording.folder.lastPathComponent)")
    }

    private var summary: String {
        let manifest = recording.manifest
        let parts =
            [
                manifest.target.name,
                RecordingControlsView.clock(manifest.duration),
                "\(manifest.video.width) × \(manifest.video.height) at \(manifest.video.frameRate) fps",
            ] + (manifest.camera == nil ? [] : ["With camera"])
            + (manifest.stoppedEarly == nil ? [] : ["Stopped early"])
        return parts.joined(separator: " · ")
    }
}
