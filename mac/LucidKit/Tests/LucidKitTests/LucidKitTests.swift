import AVFoundation
import Foundation
import Testing

@testable import LucidKit

@Suite struct MenuTests {
    @Test func menuListsTheFiveItemsInOrder() {
        #expect(MenuCommand.sections.flatMap { $0 } == [.newScreenshot, .newRecording, .openLibrary, .settings, .quit])
        #expect(
            MenuCommand.sections.flatMap { $0 }.map(\.title)
                == ["New Screenshot", "New Recording", "Open Library", "Settings…", "Quit Lucid"])
    }

    @Test func everyItemIsEnabledNowThatScreenshotsAndRecordingShip() {
        let enabled = MenuCommand.allCases.filter { $0.isEnabled(in: .current) }
        #expect(enabled == [.newScreenshot, .newRecording, .openLibrary, .settings, .quit])
    }

    @Test func eachCaptureItemFollowsItsOwnFeature() {
        let screenshotsOnly = CaptureFeatures(screenshots: true, recording: false)
        #expect(MenuCommand.newScreenshot.isEnabled(in: screenshotsOnly))
        #expect(!MenuCommand.newRecording.isEnabled(in: screenshotsOnly))
        #expect(MenuCommand.newRecording.isEnabled(in: CaptureFeatures(screenshots: false, recording: true)))
    }

    @Test func keyEquivalentsAreDistinct() {
        #expect(Set(MenuCommand.allCases.map(\.keyEquivalent)).count == MenuCommand.allCases.count)
    }
}

@Suite struct PermissionTests {
    @Test(arguments: [
        (Permission.screenRecording, "Privacy_ScreenCapture"),
        (.camera, "Privacy_Camera"),
        (.microphone, "Privacy_Microphone"),
        (.inputMonitoring, "Privacy_ListenEvent"),
    ])
    func settingsURLOpensThatPermissionsPane(permission: Permission, anchor: String) {
        #expect(
            permission.settingsURL.absoluteString
                == "x-apple.systempreferences:com.apple.preference.security?\(anchor)")
    }

    @Test(arguments: [
        (AVAuthorizationStatus.authorized, PermissionState.granted),
        (.notDetermined, .notDetermined),
        (.denied, .denied),
        (.restricted, .restricted),
    ])
    func authorizationStatusMapsToState(status: AVAuthorizationStatus, state: PermissionState) {
        #expect(SystemPermissionReader.state(from: status) == state)
    }

    @Test func screenRecordingAsksForARelaunchOnlyWhenNotGranted() {
        #expect(PermissionState.notGranted.guidance(for: .screenRecording).contains("reopen Lucid"))
        #expect(!PermissionState.notGranted.guidance(for: .camera).contains("reopen"))
        #expect(PermissionState.granted.guidance(for: .screenRecording) == "Nothing to do.")
    }
}

final class FakeReader: PermissionReading, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Permission: PermissionState]

    init(_ values: [Permission: PermissionState]) { self.values = values }

    func set(_ permission: Permission, _ state: PermissionState) {
        lock.withLock { values[permission] = state }
    }

    func state(of permission: Permission) -> PermissionState {
        lock.withLock { values[permission] ?? .notDetermined }
    }
}

@MainActor
@Suite struct PermissionsModelTests {
    @Test func readsEveryPermissionOnCreation() {
        let reader = FakeReader([
            .screenRecording: .notGranted, .camera: .granted, .microphone: .denied, .inputMonitoring: .notGranted,
        ])
        let model = PermissionsModel(reader: reader) { _ in }
        #expect(model.state(of: .screenRecording) == .notGranted)
        #expect(model.state(of: .camera) == .granted)
        #expect(model.state(of: .microphone) == .denied)
        #expect(!model.allGranted)
    }

    @Test func refreshPicksUpAChangeMadeInSystemSettings() {
        let reader = FakeReader([
            .screenRecording: .granted, .camera: .granted, .microphone: .notDetermined, .inputMonitoring: .granted,
        ])
        let model = PermissionsModel(reader: reader) { _ in }
        reader.set(.microphone, .granted)
        model.refresh()
        #expect(model.state(of: .microphone) == .granted)
        #expect(model.allGranted)
    }

    @Test func openSettingsOpensTheMatchingPane() {
        var opened: [URL] = []
        let model = PermissionsModel(reader: FakeReader([:])) { opened.append($0) }
        for permission in Permission.allCases { model.openSettings(for: permission) }
        #expect(opened == Permission.allCases.map(\.settingsURL))
    }
}

@MainActor
@Suite struct WelcomeStoreTests {
    @Test func welcomeShowsUntilFinished() throws {
        let suite = "LucidKitTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WelcomeStore(defaults: defaults)
        #expect(store.needsWelcome)
        store.markFinished()
        #expect(!WelcomeStore(defaults: defaults).needsWelcome)
    }
}
