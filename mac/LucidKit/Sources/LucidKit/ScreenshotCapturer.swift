import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

/// What the person picked to capture.
public enum CaptureTarget: Equatable, Sendable {
    case region(RegionCapture)
    case window(CGWindowID)
    case display(CGDirectDisplayID)
}

/// A captured image with the scale it was taken at.
public struct CapturedImage: @unchecked Sendable {
    public var image: CGImage
    public var scale: CGFloat
}

public enum CaptureError: LocalizedError, Equatable {
    case screenRecordingDenied
    case displayGone
    case windowGone
    case failed(String)

    /// Maps what ScreenCaptureKit throws to what the person can act on.
    public init(_ error: any Error) {
        if let error = error as? CaptureError {
            self = error
            return
        }
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain, nsError.code == SCStreamError.userDeclined.rawValue {
            self = .screenRecordingDenied
        } else {
            self = .failed(nsError.localizedDescription)
        }
    }

    public var errorDescription: String? {
        switch self {
        case .screenRecordingDenied: "Screen Recording is off for Lucid."
        case .displayGone: "That display is no longer connected."
        case .windowGone: "That window closed before Lucid could capture it."
        case .failed(let message): "The screenshot failed: \(message)"
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .screenRecordingDenied: PermissionState.notGranted.guidance(for: .screenRecording)
        case .displayGone, .windowGone: "Try again."
        case .failed: nil
        }
    }
}

/// Takes full-resolution screenshots with ScreenCaptureKit.
public struct ScreenshotCapturer: Sendable {
    public init() {}

    public func capture(_ target: CaptureTarget) async throws(CaptureError) -> CapturedImage {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let ownApp = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            switch target {
            case .display(let id):
                guard let display = content.displays.first(where: { $0.displayID == id }) else {
                    throw CaptureError.displayGone
                }
                let filter = SCContentFilter(display: display, excludingApplications: ownApp, exceptingWindows: [])
                let configuration = Self.configuration(filter: filter, size: nil)
                return try await Self.shoot(filter: filter, configuration: configuration)

            case .region(let region):
                guard let display = content.displays.first(where: { $0.displayID == region.displayID }) else {
                    throw CaptureError.displayGone
                }
                let filter = SCContentFilter(display: display, excludingApplications: ownApp, exceptingWindows: [])
                let configuration = Self.configuration(filter: filter, size: region.pixelSize)
                configuration.sourceRect = region.sourceRect
                return try await Self.shoot(filter: filter, configuration: configuration)

            case .window(let id):
                guard let window = content.windows.first(where: { $0.windowID == id }) else {
                    throw CaptureError.windowGone
                }
                let filter = SCContentFilter(desktopIndependentWindow: window)
                let configuration = Self.configuration(filter: filter, size: nil)
                configuration.ignoreShadowsSingleWindow = true
                return try await Self.shoot(filter: filter, configuration: configuration)
            }
        } catch {
            throw CaptureError(error)
        }
    }

    /// Output at the content's own pixel size unless `size` says otherwise, never scaled down.
    static func configuration(filter: SCContentFilter, size: PixelSize?) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        let pixels = size ?? PixelSize(points: filter.contentRect.size, scale: CGFloat(filter.pointPixelScale))
        configuration.width = pixels.width
        configuration.height = pixels.height
        configuration.captureResolution = .best
        configuration.scalesToFit = false
        configuration.showsCursor = false
        return configuration
    }

    static func shoot(filter: SCContentFilter, configuration: SCStreamConfiguration) async throws -> CapturedImage {
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        return CapturedImage(image: image, scale: CGFloat(filter.pointPixelScale))
    }
}
