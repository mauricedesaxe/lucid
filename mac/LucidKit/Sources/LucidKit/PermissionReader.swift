import AVFoundation
import CoreGraphics

/// Reads the current state of a permission.
public protocol PermissionReading: Sendable {
    func state(of permission: Permission) -> PermissionState
}

/// Reads permission state from macOS without prompting.
public struct SystemPermissionReader: PermissionReading {
    public init() {}

    public func state(of permission: Permission) -> PermissionState {
        switch permission {
        case .screenRecording:
            // macOS caches this per process: a grant shows after Lucid relaunches.
            CGPreflightScreenCaptureAccess() ? .granted : .notGranted
        case .camera:
            Self.state(from: AVCaptureDevice.authorizationStatus(for: .video))
        case .microphone:
            Self.state(from: AVCaptureDevice.authorizationStatus(for: .audio))
        case .inputMonitoring:
            CGPreflightListenEventAccess() ? .granted : .notGranted
        }
    }

    public static func state(from status: AVAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized: .granted
        case .notDetermined: .notDetermined
        case .denied: .denied
        case .restricted: .restricted
        @unknown default: .notGranted
        }
    }
}
