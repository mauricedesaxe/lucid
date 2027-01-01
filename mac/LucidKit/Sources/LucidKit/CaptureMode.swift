/// How the picker chooses what to capture.
public enum CaptureMode: String, CaseIterable, Identifiable, Sendable {
    case region
    case window
    case display

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .region: "Region"
        case .window: "Window"
        case .display: "Display"
        }
    }

    public var systemImage: String {
        switch self {
        case .region: "rectangle.dashed"
        case .window: "macwindow"
        case .display: "display"
        }
    }

    /// The key that switches to this mode while the picker is open.
    public var key: Character {
        switch self {
        case .region: "1"
        case .window: "2"
        case .display: "3"
        }
    }

    public var hint: String {
        switch self {
        case .region: "Drag to select an area. Esc cancels."
        case .window: "Click a window. Esc cancels."
        case .display: "Click a display. Esc cancels."
        }
    }

    public init?(key: Character) {
        guard let mode = Self.allCases.first(where: { $0.key == key }) else { return nil }
        self = mode
    }
}
