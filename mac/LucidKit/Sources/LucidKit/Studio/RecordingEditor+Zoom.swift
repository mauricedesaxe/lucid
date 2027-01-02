import Foundation

/// The studio's zoom, crop and pointer edits. Each is a revision of project.json, like a trim or a cut.
extension RecordingEditorModel {
    /// The zoom picked on the timeline, when it is in the current edit.
    public var zoom: ZoomSegment? { edit.zooms.first { $0.id == selectedZoom } }

    /// Replaces the zooms with those proposed from the pointer's presses and the typing bursts.
    public func proposeZooms() {
        guard let cursorTrack else {
            message = "This recording has no pointer track, so Lucid cannot propose zooms."
            return
        }
        let proposed = ZoomProposals.propose(from: cursorTrack, duration: duration)
        guard !proposed.isEmpty else {
            message = "Lucid found no clicks or typing in this recording to zoom on."
            return
        }
        let count = proposed.count == 1 ? "1 zoom" : "\(proposed.count) zooms"
        if apply(
            edit.replacingZooms(with: proposed, duration: duration), change: "Proposed \(count) from clicks and typing")
        {
            selectedZoom = edit.zooms.first?.id
        }
    }

    /// Adds a zoom over the selected span, on the pointer where it is at the span's start.
    public func zoomSelection() {
        guard let span = selection, span.length > 0 else { return }
        let focus = frames.framing.follow?.position(at: span.start).clamped ?? NormalizedPoint(x: 0.5, y: 0.5)
        let zoom = ZoomSegment(span: span, focus: focus)
        if apply(
            edit.settingZoom(zoom, duration: duration),
            change: "Zoomed \(Self.stamp(span.start))–\(Self.stamp(span.end))", tooShort: Self.zoomTooShort)
        {
            selection = nil
            selectedZoom = zoom.id
        }
    }

    static let zoomTooShort = "A zoom lasts at least \(stamp(ZoomSegment.shortest)), so Lucid kept the edit as it was."

    /// Changes the picked zoom to `change` of it, as one revision named `label`.
    public func changeZoom(_ label: String, _ change: (inout ZoomSegment) -> Void) {
        guard var zoom else { return }
        change(&zoom)
        apply(
            edit.settingZoom(zoom, duration: duration),
            change: "\(label) of the zoom at \(Self.stamp(zoom.span.start))", tooShort: Self.zoomTooShort)
    }

    public func setZoomLevel(_ level: Double) {
        changeZoom("Zoom level \(Self.rateText(level))") { $0.level = level }
    }

    public func setZoomEasing(_ easing: ZoomEasing) {
        changeZoom("\(easing.title) easing") { $0.easing = easing }
    }

    public func setZoomFollowsCursor(_ follows: Bool) {
        changeZoom(follows ? "Follow the cursor" : "Stay on one point") { $0.followsCursor = follows }
    }

    /// Moves the picked zoom's start or end to `time` of the recording.
    public func setZoomSpan(start: Double? = nil, end: Double? = nil) {
        changeZoom(start != nil ? "Moved the start" : "Moved the end") { zoom in
            zoom.span = TimeSpan(start: start ?? zoom.span.start, end: end ?? zoom.span.end)
        }
    }

    /// Makes the picked zoom last `seconds`, from the same start.
    public func setZoomDuration(_ seconds: Double) {
        changeZoom("Duration \(Self.stamp(seconds))") { zoom in
            zoom.span = TimeSpan(start: zoom.span.start, end: zoom.span.start + seconds)
        }
    }

    /// Zooms the picked zoom on `point` of the output shown now, and stops it following the cursor.
    public func setZoomFocus(output point: NormalizedPoint) {
        let focus = frames.framing.source(ofOutput: point, at: sourceTime)
        changeZoom("Moved the focus") { zoom in
            zoom.focus = focus
            zoom.followsCursor = false
        }
    }

    public func deleteZoom() {
        guard let zoom else { return }
        apply(edit.removingZoom(zoom.id), change: "Removed the zoom at \(Self.stamp(zoom.span.start))")
        selectedZoom = nil
    }

    /// Crops the picture to `rect` of the output shown now, grown to the picture's shape.
    public func crop(output rect: NormalizedRect) {
        let cropped = edit.cropping(to: frames.framing.source(ofOutput: rect, at: sourceTime))
        let share = Int(((cropped.crop?.width ?? 1) * 100).rounded())
        apply(cropped, change: "Cropped to \(share)% of the picture")
    }

    public func removeCrop() {
        apply(edit.cropping(to: nil), change: "Removed the crop")
    }

    public func setCursor(_ style: CursorStyle) {
        let change =
            style.shown == edit.cursor.shown
            ? (style.smoothed ? "Smoothed the cursor" : "Cursor as recorded")
            : (style.shown ? "Showed the cursor" : "Hid the cursor")
        var next = edit
        next.cursor = style
        apply(next, change: change)
    }
}
