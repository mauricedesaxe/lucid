import Foundation

/// The studio's camera layout and video frame edits. Each is a revision of project.json, like a trim or a cut.
extension RecordingEditorModel {
    /// Changes the camera's layout as `change` says, as one revision named `label`.
    public func changeCamera(_ label: String, _ change: (inout CameraLayout) -> Void) {
        guard var layout = cameraLayout else { return }
        change(&layout)
        layout.size = min(max(layout.size, CameraLayout.sizes.lowerBound), CameraLayout.sizes.upperBound)
        var next = edit
        next.camera = layout
        apply(next, change: label)
    }

    public func setCameraShown(_ shown: Bool) {
        changeCamera(shown ? "Showed the camera" : "Hid the camera") { $0.shown = shown }
    }

    public func setCameraPlacement(_ placement: CameraLayout.Placement) {
        changeCamera("Camera as a \(placement == .bubble ? "bubble" : "side panel")") { $0.placement = placement }
    }

    public func setCameraShape(_ shape: CameraLayout.Shape) {
        changeCamera("Camera shape \(shape.title.lowercased())") { $0.shape = shape }
    }

    public func setCameraSize(_ size: Double) {
        let size = min(max(size, CameraLayout.sizes.lowerBound), CameraLayout.sizes.upperBound)
        changeCamera("Camera size \(Int((size * 100).rounded()))%") { $0.size = size }
    }

    public func setCameraCorner(_ corner: CameraLayout.Corner) {
        changeCamera("Camera \(corner.title.lowercased())") { $0.corner = corner }
    }

    /// Hides the camera over the selected span.
    public func hideCameraInSelection() {
        guard let span = selection, span.length > 0 else { return }
        changeCamera("Hid the camera \(Self.stamp(span.start))–\(Self.stamp(span.end))") { $0 = $0.hiding(span) }
    }

    /// Shows the camera again over the selected span.
    public func showCameraInSelection() {
        guard let span = selection, span.length > 0 else { return }
        changeCamera("Showed the camera \(Self.stamp(span.start))–\(Self.stamp(span.end))") { $0 = $0.showing(span) }
    }

    /// Whether the camera shows at the player's recording moment.
    public var cameraShowsNow: Bool { cameraLayout?.shows(at: sourceTime) ?? false }

    /// Sets what the picture sits on; nil shows the picture alone.
    public func setFrame(_ style: FrameStyle?, change: String) {
        var next = edit
        next.frame = style.map { style in
            var style = style
            style.padding = min(max(style.padding, FrameStyle.paddings.lowerBound), FrameStyle.paddings.upperBound)
            style.cornerRadius = min(
                max(style.cornerRadius, StillStyle.cornerRadiusRange.lowerBound),
                StillStyle.cornerRadiusRange.upperBound)
            style.shadow = min(max(style.shadow, 0), 1)
            return style
        }
        apply(next, change: change)
    }

    /// Changes the frame as `change` says, starting from the standard frame when there is none.
    public func changeFrame(_ label: String, _ change: (inout FrameStyle) -> Void) {
        var style = edit.frame ?? .standard
        change(&style)
        setFrame(style, change: label)
    }
}
