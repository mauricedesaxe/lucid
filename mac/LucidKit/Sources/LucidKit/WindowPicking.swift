import CoreGraphics
import Foundation

/// A window on screen that can be captured.
public struct WindowCandidate: Equatable, Sendable {
    public var id: CGWindowID
    /// The window's frame in Core Graphics global points (y down).
    public var frame: CGRect
    public var ownerPID: pid_t
    public var layer: Int
    public var alpha: Double
    public var ownerName: String

    public init(id: CGWindowID, frame: CGRect, ownerPID: pid_t, layer: Int, alpha: Double = 1, ownerName: String = "") {
        self.id = id
        self.frame = frame
        self.ownerPID = ownerPID
        self.layer = layer
        self.alpha = alpha
        self.ownerName = ownerName
    }

    /// Reads one entry of `CGWindowListCopyWindowInfo`.
    public init?(windowInfo info: [String: Any]) {
        guard
            let number = info[kCGWindowNumber as String] as? Int,
            let pid = info[kCGWindowOwnerPID as String] as? Int,
            let layer = info[kCGWindowLayer as String] as? Int,
            let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
            let bounds = CGRect(dictionaryRepresentation: boundsInfo)
        else { return nil }
        self.init(
            id: CGWindowID(number),
            frame: bounds,
            ownerPID: pid_t(pid),
            layer: layer,
            alpha: info[kCGWindowAlpha as String] as? Double ?? 1,
            ownerName: info[kCGWindowOwnerName as String] as? String ?? ""
        )
    }
}

public enum WindowPicking {
    /// The frontmost ordinary window under a Core Graphics global point.
    ///
    /// `windows` is in front-to-back order, as `CGWindowListCopyWindowInfo` returns it. Menus, the Dock,
    /// invisible windows and Lucid's own windows are skipped.
    public static func window(at point: CGPoint, in windows: [WindowCandidate], excluding ownPID: pid_t)
        -> WindowCandidate?
    {
        windows.first { window in
            window.layer == 0
                && window.alpha > 0
                && window.ownerPID != ownPID
                && window.frame.width >= 1 && window.frame.height >= 1
                && window.frame.contains(point)
        }
    }
}
