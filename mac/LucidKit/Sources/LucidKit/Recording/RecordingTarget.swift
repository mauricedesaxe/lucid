import AppKit
import ScreenCaptureKit

/// What a recording captures.
public enum RecordingTarget: Sendable, Equatable {
    /// A whole display.
    case display(CGDirectDisplayID)
    /// One window, wherever it moves and even when other windows cover it.
    case window(CGWindowID)
    /// A rectangle of a display, in points from the display's top-left corner.
    case region(CGDirectDisplayID, CGRect)
    /// The camera alone, through AVFoundation, with no Screen Recording permission needed.
    case camera

    public enum Kind: String, Codable, Sendable, CaseIterable, Identifiable {
        case display
        case window
        case region
        case camera

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .display: "Display"
            case .window: "Window"
            case .region: "Area"
            case .camera: "Camera"
            }
        }
    }

    public var kind: Kind {
        switch self {
        case .display: .display
        case .window: .window
        case .region: .region
        case .camera: .camera
        }
    }
}

/// A target resolved against what ScreenCaptureKit can capture right now.
struct ResolvedTarget {
    var filter: SCContentFilter
    /// The region to crop from the display, in display points; nil for the whole picture.
    var sourceRect: CGRect?
    /// Where the picture sits on screen, in global points.
    var screenRect: CGRect
    var size: CaptureSize
    var name: String

    enum Failure: Error, Equatable, LocalizedError {
        case displayGone
        case windowGone
        case notAScreen

        var errorDescription: String? {
            switch self {
            case .displayGone: "That display is no longer connected."
            case .windowGone: "That window has closed."
            case .notAScreen: "A camera recording has no screen to capture."
            }
        }
    }

    /// Lucid's own windows (countdown, controls) are always left out of the picture.
    @MainActor
    static func resolve(_ target: RecordingTarget, in content: SCShareableContent) async throws -> ResolvedTarget {
        let lucid = content.applications.filter { $0.processID == getpid() }
        func display(_ id: CGDirectDisplayID) throws -> SCDisplay {
            guard let display = content.displays.first(where: { $0.displayID == id }) else { throw Failure.displayGone }
            return display
        }
        switch target {
        case .display(let id):
            let display = try display(id)
            let filter = SCContentFilter(display: display, excludingApplications: lucid, exceptingWindows: [])
            let info = SCShareableContent.info(for: filter)
            return ResolvedTarget(
                filter: filter, sourceRect: nil, screenRect: display.frame,
                size: CaptureSize(points: display.frame.size, scale: CGFloat(info.pointPixelScale)),
                name: displayName(display))
        case .region(let id, let rect):
            let display = try display(id)
            let filter = SCContentFilter(display: display, excludingApplications: lucid, exceptingWindows: [])
            let info = SCShareableContent.info(for: filter)
            return ResolvedTarget(
                filter: filter, sourceRect: rect,
                screenRect: rect.offsetBy(dx: display.frame.minX, dy: display.frame.minY),
                size: CaptureSize(points: rect.size, scale: CGFloat(info.pointPixelScale)),
                name: "Area of \(displayName(display))")
        case .window(let id):
            guard let window = content.windows.first(where: { $0.windowID == id }) else { throw Failure.windowGone }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let info = SCShareableContent.info(for: filter)
            return ResolvedTarget(
                filter: filter, sourceRect: nil, screenRect: window.frame,
                size: CaptureSize(points: window.frame.size, scale: CGFloat(info.pointPixelScale)),
                name: windowName(window))
        case .camera:
            throw Failure.notAScreen
        }
    }

    @MainActor
    static func displayName(_ display: SCDisplay) -> String {
        NSScreen.screens.first { $0.displayID == display.displayID }?.localizedName ?? "Display \(display.displayID)"
    }

    static func windowName(_ window: SCWindow) -> String {
        let app = window.owningApplication?.applicationName ?? "Window"
        guard let title = window.title, !title.isEmpty else { return app }
        return "\(app) – \(title)"
    }
}
