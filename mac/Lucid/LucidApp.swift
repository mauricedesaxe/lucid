import LucidKit
import SwiftUI

@main
struct LucidApp: App {
    @State private var permissions = PermissionsModel.live()
    @State private var screenshots: ScreenshotController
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

        Settings {
            SettingsView(model: permissions, screenshots: screenshots)
        }
    }

    init() {
        // Register the global shortcut at launch, before any menu or window opens.
        let controller = ScreenshotController()
        controller.start()
        _screenshots = State(initialValue: controller)
    }
}
