import LucidKit
import SwiftUI

@main
struct LucidApp: App {
    @State private var permissions = PermissionsModel.live()
    @State private var screenshots: ScreenshotController
    @State private var recording: RecordingController
    private let welcome = WelcomeStore()

    var body: some Scene {
        MenuBarExtra("Lucid", systemImage: "camera.aperture") {
            LucidMenu(screenshots: screenshots)
        }

        Window("Welcome to Lucid", id: SceneID.welcome) {
            WelcomeView(model: permissions) { welcome.markFinished() }
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(welcome.needsWelcome ? .presented : .suppressed)

        Window("New Recording", id: SceneID.newRecording) {
            NewRecordingView(controller: recording)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)

        Window("Recording", id: SceneID.recordingControls) {
            RecordingControlsView(controller: recording)
        }
        .windowStyle(.plain)
        .windowResizability(.contentSize)
        .windowLevel(.floating)
        .defaultLaunchBehavior(.suppressed)

        Settings {
            SettingsView(model: permissions, screenshots: screenshots)
        }
    }

    init() {
        // Register the global shortcut at launch, before any menu or window opens.
        let recording = RecordingController()
        let controller = ScreenshotController(recordings: recording)
        controller.start()
        recording.showLibrary = { controller.showLibrary() }
        Task { await recording.recoverInterrupted() }
        _screenshots = State(initialValue: controller)
        _recording = State(initialValue: recording)
    }
}
