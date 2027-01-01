import LucidKit
import SwiftUI

@main
struct LucidApp: App {
    @State private var permissions = PermissionsModel.live()
    private let welcome = WelcomeStore()

    var body: some Scene {
        MenuBarExtra("Lucid", systemImage: "camera.aperture") {
            LucidMenu()
        }

        Window("Welcome to Lucid", id: SceneID.welcome) {
            WelcomeView(model: permissions) { welcome.markFinished() }
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(welcome.needsWelcome ? .presented : .suppressed)

        Window("Lucid Library", id: SceneID.library) {
            LibraryView()
        }
        .defaultLaunchBehavior(.suppressed)

        Settings {
            SettingsView(model: permissions)
        }
    }
}
