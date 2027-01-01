import Foundation
import Observation

/// The permission states the welcome window and Settings show.
@MainActor
@Observable
public final class PermissionsModel {
    public private(set) var states: [Permission: PermissionState]

    private let reader: any PermissionReading
    private let openURL: @MainActor (URL) -> Void

    public init(reader: any PermissionReading, openURL: @escaping @MainActor (URL) -> Void) {
        self.reader = reader
        self.openURL = openURL
        states = Dictionary(uniqueKeysWithValues: Permission.allCases.map { ($0, reader.state(of: $0)) })
    }

    public func state(of permission: Permission) -> PermissionState {
        states[permission] ?? .notDetermined
    }

    public var allGranted: Bool {
        Permission.allCases.allSatisfy { state(of: $0).isGranted }
    }

    public func refresh() {
        for permission in Permission.allCases {
            let next = reader.state(of: permission)
            if states[permission] != next { states[permission] = next }
        }
    }

    public func openSettings(for permission: Permission) {
        openURL(permission.settingsURL)
    }
}
