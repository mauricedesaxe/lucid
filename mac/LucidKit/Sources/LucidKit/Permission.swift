import Foundation

/// A macOS privacy permission Lucid needs for capture.
public enum Permission: String, CaseIterable, Identifiable, Sendable {
    case screenRecording
    case camera
    case microphone
    case inputMonitoring

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .screenRecording: "Screen Recording"
        case .camera: "Camera"
        case .microphone: "Microphone"
        case .inputMonitoring: "Input Monitoring"
        }
    }

    public var systemImage: String {
        switch self {
        case .screenRecording: "rectangle.dashed.badge.record"
        case .camera: "camera"
        case .microphone: "mic"
        case .inputMonitoring: "keyboard"
        }
    }

    /// Why Lucid asks for this permission, in one sentence.
    public var purpose: String {
        switch self {
        case .screenRecording:
            "Lucid needs it to take screenshots and record your screen, windows and system audio."
        case .camera:
            "Lucid uses it for talking-head videos, beside your screen or on their own."
        case .microphone:
            "Lucid uses it to record your voice with screen and camera videos."
        case .inputMonitoring:
            "Lucid uses it to notice when you type while recording, never which keys, so the studio can follow your typing."
        }
    }

    /// The anchor of this permission's pane under Privacy & Security.
    public var privacyAnchor: String {
        switch self {
        case .screenRecording: "Privacy_ScreenCapture"
        case .camera: "Privacy_Camera"
        case .microphone: "Privacy_Microphone"
        case .inputMonitoring: "Privacy_ListenEvent"
        }
    }

    /// Opens System Settings at this permission's pane.
    public var settingsURL: URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?\(privacyAnchor)")!
    }
}

/// What macOS reports about one permission.
public enum PermissionState: Equatable, Sendable {
    /// The person allowed it.
    case granted
    /// macOS has not asked yet.
    case notDetermined
    /// The person turned it off.
    case denied
    /// A device management profile or parental control blocks it.
    case restricted
    /// Not allowed; macOS does not say whether it ever asked (Screen Recording).
    case notGranted

    public var label: String {
        switch self {
        case .granted: "Allowed"
        case .notDetermined: "Not asked yet"
        case .denied: "Turned off"
        case .restricted: "Blocked"
        case .notGranted: "Not allowed"
        }
    }

    public var isGranted: Bool { self == .granted }

    /// What the person can do next, in one sentence.
    public func guidance(for permission: Permission) -> String {
        switch self {
        case .granted:
            "Nothing to do."
        case .notDetermined:
            "macOS asks the first time Lucid uses it."
        case .denied:
            "Turn Lucid on in System Settings."
        case .restricted:
            "A profile on this Mac blocks it. Ask whoever manages this Mac."
        case .notGranted:
            permission == .screenRecording
                ? "Turn Lucid on in System Settings, then quit and reopen Lucid."
                : "Turn Lucid on in System Settings."
        }
    }
}
