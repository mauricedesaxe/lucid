import LucidKit
import SwiftUI

@MainActor
private final class LucidDelegate: NSObject, NSApplicationDelegate {
    let subscriptions = SubscriptionHost()

    func applicationDidFinishLaunching(_ notification: Notification) {
        subscriptions.resume()
    }
}

@main
private enum LucidMain {
    @MainActor static func main() {
        if CommandLine.arguments.dropFirst() == [CodexAudio.flag] {
            do { try CodexAudio.serve() } catch { exit(EXIT_FAILURE) }
        } else {
            LucidApp.main()
        }
    }
}

struct LucidApp: App {
    @State private var permissions = PermissionsModel.live()
    @State private var screenshots: ScreenshotController
    @State private var recording: RecordingController
    @NSApplicationDelegateAdaptor(LucidDelegate.self) private var delegate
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
            SettingsView(model: permissions, screenshots: screenshots, subscriptions: delegate.subscriptions)
        }
    }

    init() {
        // Register the global shortcut at launch, before any menu or window opens.
        let recording = RecordingController()
        let controller = ScreenshotController(recordings: recording)
        controller.start()
        recording.showLibrary = { controller.showLibrary() }
        Task {
            await recording.recoverInterrupted()
            await recording.finishFastStart()
        }
        _screenshots = State(initialValue: controller)
        _recording = State(initialValue: recording)
        #if DEBUG
            let environment = ProcessInfo.processInfo.environment
            if let folder = environment[LiveMicrophoneTake.environmentKey] {
                Task { @MainActor in
                    await LiveMicrophoneTake.run(
                        into: URL(filePath: folder), playTone: environment[LiveMicrophoneTake.toneKey] != "0")
                    NSApp.terminate(nil)
                }
            }
        #endif
    }
}
