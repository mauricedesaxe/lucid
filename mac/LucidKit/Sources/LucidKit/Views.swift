import AppKit
import SwiftUI

/// Window identifiers shared by the app and its menu.
public enum SceneID {
    public static let welcome = "welcome"
    public static let library = "library"
    public static let newRecording = "new-recording"
    public static let recordingControls = "recording-controls"
    public static let editor = "editor"
}

extension PermissionsModel {
    /// A model reading macOS and opening System Settings through the workspace.
    public static func live() -> PermissionsModel {
        PermissionsModel(reader: SystemPermissionReader()) { url in
            // Lucid is listed under Input Monitoring only once it has asked.
            if url == Permission.inputMonitoring.settingsURL { _ = CGRequestListenEventAccess() }
            NSWorkspace.shared.open(url)
        }
    }
}

/// The menu bar menu. Each item brings Lucid forward before it opens a window.
public struct LucidMenu: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    private let screenshots: ScreenshotController
    private let features: CaptureFeatures

    public init(screenshots: ScreenshotController, features: CaptureFeatures = .current) {
        self.screenshots = screenshots
        self.features = features
    }

    public var body: some View {
        ForEach(Array(MenuCommand.sections.enumerated()), id: \.offset) { index, section in
            if index > 0 { Divider() }
            ForEach(section) { command in
                Button(command.title) { perform(command) }
                    .keyboardShortcut(KeyEquivalent(command.keyEquivalent), modifiers: .command)
                    .disabled(!command.isEnabled(in: features))
            }
        }
    }

    private func perform(_ command: MenuCommand) {
        switch command {
        case .newScreenshot:
            screenshots.takeScreenshot()
        case .newRecording:
            NSApp.activate()
            openWindow(id: SceneID.newRecording)
        case .openLibrary:
            screenshots.showLibrary()
        case .settings:
            NSApp.activate()
            openSettings()
        case .quit:
            NSApp.terminate(nil)
        }
    }
}

/// One permission: its state, why Lucid needs it and a way to change it.
struct PermissionRow: View {
    let permission: Permission
    let state: PermissionState
    let open: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: permission.systemImage)
                .font(.title2)
                .frame(width: 28)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(permission.title).font(.headline)
                    Spacer()
                    Label(
                        state.label, systemImage: state.isGranted ? "checkmark.circle.fill" : "exclamationmark.circle"
                    )
                    .foregroundStyle(state.isGranted ? .green : .orange)
                    .font(.subheadline)
                }
                Text(permission.purpose)
                    .fixedSize(horizontal: false, vertical: true)
                if !state.isGranted {
                    Text(state.guidance(for: permission))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button("Open System Settings", action: open)
                    .controlSize(.small)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("permission-\(permission.rawValue)")
    }
}

/// Every permission Lucid asks for, refreshed while visible so a change in System Settings shows.
public struct PermissionsList: View {
    let model: PermissionsModel

    public init(model: PermissionsModel) {
        self.model = model
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(Permission.allCases) { permission in
                PermissionRow(permission: permission, state: model.state(of: permission)) {
                    model.openSettings(for: permission)
                }
            }
        }
        .task {
            while !Task.isCancelled {
                model.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

/// Shown on first launch: what Lucid needs and where to allow it.
public struct WelcomeView: View {
    @Environment(\.dismissWindow) private var dismissWindow

    let model: PermissionsModel
    let onFinish: () -> Void

    public init(model: PermissionsModel, onFinish: @escaping () -> Void) {
        self.model = model
        self.onFinish = onFinish
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Welcome to Lucid").font(.largeTitle.bold())
                Text("Lucid lives in your menu bar. Before it can capture, macOS needs your permission for these.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            PermissionsList(model: model)
            HStack {
                Text("You can change these later in Lucid's Settings.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(model.allGranted ? "Done" : "Later") {
                    onFinish()
                    dismissWindow(id: SceneID.welcome)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(28)
        .frame(width: 520)
        .onAppear { NSApp.activate() }
    }
}

/// Settings: the screenshot shortcut and library folder, permission state, and a way back to the welcome window.
public struct SettingsView: View {
    @Environment(\.openWindow) private var openWindow

    let model: PermissionsModel
    let screenshots: ScreenshotController
    let subscriptions: SubscriptionHost
    @State private var showingSubscriptions = false

    public init(
        model: PermissionsModel, screenshots: ScreenshotController, subscriptions: SubscriptionHost
    ) {
        self.subscriptions = subscriptions
        self.model = model
        self.screenshots = screenshots
    }

    public var body: some View {
        Form {
            Section("Screenshots") {
                LabeledContent("Screenshot shortcut") {
                    ShortcutRecorder(screenshots: screenshots)
                }
                LabeledContent("Library folder") {
                    HStack {
                        Text(
                            screenshots.library.folder.path(percentEncoded: false).replacingOccurrences(
                                of: NSHomeDirectory(), with: "~")
                        )
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        Button("Show in Finder") { screenshots.library.revealFolder() }
                            .controlSize(.small)
                    }
                }
            }
            Section("Processing") {
                LabeledContent {
                    Button("Subscription Settings…") { showingSubscriptions = true }
                        .sheet(isPresented: $showingSubscriptions) { SubscriptionSettings(host: subscriptions) }
                } label: {
                    Text("Route B")
                    Text(subscriptions.status).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Section("Permissions") {
                PermissionsList(model: model)
                    .padding(.vertical, 4)
            }
            Section {
                Button("Show Welcome Again") { openWindow(id: SceneID.welcome) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }
}
