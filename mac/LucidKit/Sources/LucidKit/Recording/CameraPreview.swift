import AppKit
import AVFoundation

/// The floating camera preview shown while the camera records. It is one of Lucid's own windows,
/// so it never shows in a screen recording; drag it anywhere.
@MainActor
final class CameraPreview {
    static let size = CGSize(width: 288, height: 162)

    private var panel: NSPanel?

    /// Shows the session's picture, mirrored like a mirror, at the bottom right of a display.
    func show(_ session: AVCaptureSession, on displayID: CGDirectDisplayID?) {
        close()
        let panel = NSPanel(
            contentRect: CGRect(origin: .zero, size: Self.size), styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.title = "Camera Preview"
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true

        let view = NSView(frame: CGRect(origin: .zero, size: Self.size))
        view.wantsLayer = true
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer.cornerRadius = 14
        layer.masksToBounds = true
        layer.backgroundColor = NSColor.black.cgColor
        if let connection = layer.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
        view.layer?.addSublayer(layer)
        view.setAccessibilityElement(true)
        view.setAccessibilityLabel("Camera preview")
        panel.contentView = view

        let screen = NSScreen.screens.first { $0.displayID == displayID } ?? NSScreen.main
        if let area = screen?.visibleFrame {
            panel.setFrameOrigin(CGPoint(x: area.maxX - Self.size.width - 24, y: area.minY + 24))
        }
        panel.orderFrontRegardless()
        self.panel = panel
    }

    func close() {
        panel?.close()
        panel = nil
    }
}
