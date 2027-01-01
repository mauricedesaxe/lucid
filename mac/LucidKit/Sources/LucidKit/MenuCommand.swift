/// One item of Lucid's menu bar menu.
public enum MenuCommand: String, CaseIterable, Identifiable, Sendable {
    case newScreenshot
    case newRecording
    case openLibrary
    case settings
    case quit

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .newScreenshot: "New Screenshot"
        case .newRecording: "New Recording"
        case .openLibrary: "Open Library"
        case .settings: "Settings…"
        case .quit: "Quit Lucid"
        }
    }

    /// The key pressed with Command while the menu is open.
    public var keyEquivalent: Character {
        switch self {
        case .newScreenshot: "s"
        case .newRecording: "r"
        case .openLibrary: "l"
        case .settings: ","
        case .quit: "q"
        }
    }

    /// The menu's groups, top to bottom, drawn with separators between them.
    public static let sections: [[MenuCommand]] = [
        [.newScreenshot, .newRecording],
        [.openLibrary, .settings],
        [.quit],
    ]

    public func isEnabled(in features: CaptureFeatures) -> Bool {
        switch self {
        case .newScreenshot: features.screenshots
        case .newRecording: features.recording
        case .openLibrary, .settings, .quit: true
        }
    }
}

/// Which capture features this build ships.
public struct CaptureFeatures: Equatable, Sendable {
    public var screenshots: Bool
    public var recording: Bool

    public init(screenshots: Bool, recording: Bool) {
        self.screenshots = screenshots
        self.recording = recording
    }

    /// Screenshots and recording land in later changes.
    public static let current = CaptureFeatures(screenshots: false, recording: false)
}
