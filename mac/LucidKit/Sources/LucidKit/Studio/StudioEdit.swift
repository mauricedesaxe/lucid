import Foundation

/// A span of recording time, `[start, end)` in seconds.
public struct TimeSpan: Codable, Hashable, Sendable {
    public var start: Double
    public var end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }

    public var length: Double { end - start }

    enum CodingKeys: String, CodingKey { case start, end }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        start = try container.decode(RecordingSeconds.self, forKey: .start).value
        end = try container.decode(RecordingSeconds.self, forKey: .end).value
        guard end > start else {
            throw DecodingError.dataCorruptedError(
                forKey: .end, in: container, debugDescription: "a span ends before it starts")
        }
    }
}

/// A span of recording time played faster: `rate` seconds of recording per second of output.
public struct SpeedSpan: Codable, Hashable, Sendable {
    /// The fastest a section may play; faster would leave most frames unseen.
    public static let maximumRate = 16.0

    public var span: TimeSpan
    public var rate: Double

    public init(span: TimeSpan, rate: Double) {
        self.span = span
        self.rate = rate
    }

    enum CodingKeys: String, CodingKey { case start, end, rate }

    public init(from decoder: Decoder) throws {
        span = try TimeSpan(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        rate = try container.decode(Double.self, forKey: .rate)
        guard rate.isFinite, rate > 1, rate <= Self.maximumRate else {
            throw DecodingError.dataCorruptedError(
                forKey: .rate, in: container,
                debugDescription: "a section speeds up by more than 1 and at most 16 times")
        }
    }

    public func encode(to encoder: Encoder) throws {
        try span.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(rate, forKey: .rate)
    }
}

/// How a recording is played back: the part kept by the trim, minus the cuts, with some sections sped up, the
/// picture cropped and zoomed in places, and the pointer drawn over it. Every time in it is recording time and every
/// place a fraction of the recorded picture, so the recording's files are never changed; the output is worked out
/// from them.
public struct StudioEdit: Codable, Hashable, Sendable {
    /// The shortest output an edit may leave, so a trim or cut never removes the whole recording.
    public static let shortestOutput = 0.1

    /// Recording time the output starts at.
    public var trimStart: Double
    /// Recording time the output ends at; nil plays to the end of the recording.
    public var trimEnd: Double?
    /// Spans removed, in order and apart.
    public var cuts: [TimeSpan]
    /// Sections played faster, in order and apart.
    public var speeds: [SpeedSpan]
    /// Sections shown closer, in order and apart.
    public var zooms: [ZoomSegment]
    /// The part of the picture the output shows, with the picture's shape; nil shows all of it.
    public var crop: NormalizedRect?
    public var cursor: CursorStyle
    /// Where the camera recorded beside the screen shows; nil shows it as `CameraLayout.standard` does.
    public var camera: CameraLayout?
    /// What the picture sits on; nil shows the picture alone, filling the output.
    public var frame: FrameStyle?

    /// The smallest crop, as a share of the picture's width and height.
    public static let smallestCrop = 0.1

    public init(
        trimStart: Double = 0, trimEnd: Double? = nil, cuts: [TimeSpan] = [], speeds: [SpeedSpan] = [],
        zooms: [ZoomSegment] = [], crop: NormalizedRect? = nil, cursor: CursorStyle = .standard,
        camera: CameraLayout? = nil, frame: FrameStyle? = nil
    ) {
        self.trimStart = trimStart
        self.trimEnd = trimEnd
        self.cuts = cuts
        self.speeds = speeds
        self.zooms = zooms
        self.crop = crop
        self.cursor = cursor
        self.camera = camera
        self.frame = frame
    }

    /// The recording as it is.
    public static let none = StudioEdit()

    enum CodingKeys: String, CodingKey { case trimStart, trimEnd, cuts, speeds, zooms, crop, cursor, camera, frame }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        trimStart = try container.decode(RecordingSeconds.self, forKey: .trimStart).value
        trimEnd = try container.decodeIfPresent(RecordingSeconds.self, forKey: .trimEnd)?.value
        cuts = try container.decode([TimeSpan].self, forKey: .cuts)
        speeds = try container.decode([SpeedSpan].self, forKey: .speeds)
        zooms = try container.decodeIfPresent([ZoomSegment].self, forKey: .zooms) ?? []
        crop = try container.decodeIfPresent(NormalizedRect.self, forKey: .crop)
        cursor = try container.decodeIfPresent(CursorStyle.self, forKey: .cursor) ?? .standard
        camera = try container.decodeIfPresent(CameraLayout.self, forKey: .camera)
        frame = try container.decodeIfPresent(FrameStyle.self, forKey: .frame)
        if let crop, !Self.isCrop(crop) {
            throw DecodingError.dataCorruptedError(
                forKey: .crop, in: container,
                debugDescription: "a crop has the picture's shape and keeps at least a tenth of it")
        }
        guard zip(zooms, zooms.dropFirst()).allSatisfy({ $0.span.end <= $1.span.start }) else {
            throw DecodingError.dataCorruptedError(
                forKey: .zooms, in: container, debugDescription: "zooms are out of order or overlap")
        }
        if let trimEnd, trimEnd <= trimStart {
            throw DecodingError.dataCorruptedError(
                forKey: .trimEnd, in: container, debugDescription: "the trim ends before it starts")
        }
        guard zip(cuts, cuts.dropFirst()).allSatisfy({ $0.end < $1.start }) else {
            throw DecodingError.dataCorruptedError(
                forKey: .cuts, in: container, debugDescription: "cuts are out of order or overlap")
        }
        guard zip(speeds, speeds.dropFirst()).allSatisfy({ $0.span.end <= $1.span.start }) else {
            throw DecodingError.dataCorruptedError(
                forKey: .speeds, in: container, debugDescription: "sped-up sections are out of order or overlap")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(trimStart, forKey: .trimStart)
        try container.encodeIfPresent(trimEnd, forKey: .trimEnd)
        try container.encode(cuts, forKey: .cuts)
        try container.encode(speeds, forKey: .speeds)
        // Left out while unused, so a project made before zooms keeps its bytes.
        if !zooms.isEmpty { try container.encode(zooms, forKey: .zooms) }
        try container.encodeIfPresent(crop, forKey: .crop)
        if cursor != .standard { try container.encode(cursor, forKey: .cursor) }
        try container.encodeIfPresent(camera, forKey: .camera)
        try container.encodeIfPresent(frame, forKey: .frame)
    }

    /// True for a crop with the picture's shape, inside it and keeping at least the smallest crop.
    static func isCrop(_ rect: NormalizedRect) -> Bool {
        abs(rect.width - rect.height) < 1e-9 && rect.width >= smallestCrop - 1e-9 && rect.x >= 0 && rect.y >= 0
            && rect.maxX <= 1 + 1e-9 && rect.maxY <= 1 + 1e-9
    }

    /// True when the edit changes which moments play or how fast, not only how the picture looks.
    public var changesTime: Bool { trimStart != 0 || trimEnd != nil || !cuts.isEmpty || !speeds.isEmpty }

    /// The trim's end in a recording `duration` seconds long.
    public func trimEnd(in duration: Double) -> Double { min(trimEnd ?? duration, duration) }

    /// This edit with the output starting at `time`; nil when that would leave less than the shortest output.
    public func trimmingStart(to time: Double, duration: Double) -> StudioEdit? {
        var edit = self
        edit.trimStart = max(0, time)
        return edit.checked(duration: duration)
    }

    /// This edit with the output ending at `time`, or at the end of the recording when `time` reaches it.
    public func trimmingEnd(to time: Double, duration: Double) -> StudioEdit? {
        var edit = self
        edit.trimEnd = time >= duration ? nil : time
        return edit.checked(duration: duration)
    }

    /// This edit with `span` removed too, joined with any cut it touches.
    public func cutting(_ span: TimeSpan, duration: Double) -> StudioEdit? {
        var edit = self
        edit.cuts = Self.union(cuts + [span])
        return edit.checked(duration: duration)
    }

    /// This edit with the cut at `index` put back.
    public func restoringCut(at index: Int) -> StudioEdit {
        var edit = self
        if edit.cuts.indices.contains(index) { edit.cuts.remove(at: index) }
        return edit
    }

    /// This edit with `span` played `rate` times faster, over any speed it had before.
    public func speeding(_ span: TimeSpan, rate: Double, duration: Double) -> StudioEdit? {
        guard rate > 1, rate <= SpeedSpan.maximumRate else { return nil }
        var edit = self
        edit.speeds = Self.removing(span, from: speeds) + [SpeedSpan(span: span, rate: rate)]
        edit.speeds.sort { $0.span.start < $1.span.start }
        return edit.checked(duration: duration)
    }

    /// This edit with the sped-up section at `index` back at normal speed.
    public func restoringSpeed(at index: Int) -> StudioEdit {
        var edit = self
        if edit.speeds.indices.contains(index) { edit.speeds.remove(at: index) }
        return edit
    }

    /// This edit with `zoom` in it, in place of the zoom with its id if there is one, and the other zooms taken out of
    /// its span; nil when the zoom would be shorter than the shortest zoom.
    public func settingZoom(_ zoom: ZoomSegment, duration: Double) -> StudioEdit? {
        var zoom = zoom
        zoom.span = TimeSpan(start: max(0, zoom.span.start), end: min(duration, zoom.span.end))
        zoom.level = min(max(zoom.level, ZoomSegment.levels.lowerBound), ZoomSegment.levels.upperBound)
        zoom.focus = zoom.focus.clamped
        guard zoom.span.length >= ZoomSegment.shortest - 1e-9 else { return nil }
        var edit = self
        edit.zooms = Self.removing(zoom.span, from: zooms.filter { $0.id != zoom.id }) + [zoom]
        edit.zooms.sort { $0.span.start < $1.span.start }
        return edit.checked(duration: duration)
    }

    /// This edit with the zoom `id` removed.
    public func removingZoom(_ id: UUID) -> StudioEdit {
        var edit = self
        edit.zooms.removeAll { $0.id == id }
        return edit
    }

    /// This edit with `zooms` in place of its own, as the studio proposes them.
    public func replacingZooms(with zooms: [ZoomSegment], duration: Double) -> StudioEdit? {
        var edit = self
        edit.zooms = zooms.sorted { $0.span.start < $1.span.start }
        return edit.checked(duration: duration)
    }

    /// This edit showing only `rect` of the picture, grown or moved to the picture's shape and kept inside it; nil
    /// removes the crop.
    public func cropping(to rect: NormalizedRect?) -> StudioEdit {
        var edit = self
        guard let rect else {
            edit.crop = nil
            return edit
        }
        let side = min(1, max(Self.smallestCrop, rect.width, rect.height))
        let x = min(max(rect.x + rect.width / 2 - side / 2, 0), 1 - side)
        let y = min(max(rect.y + rect.height / 2 - side / 2, 0), 1 - side)
        edit.crop = side >= 1 ? nil : NormalizedRect(x: x, y: y, width: side, height: side)
        return edit
    }

    /// The edit kept inside the recording with empty spans dropped, or nil when its output would be too short.
    func checked(duration: Double) -> StudioEdit? {
        var edit = self
        edit.trimStart = min(max(0, trimStart), duration)
        if let end = trimEnd { edit.trimEnd = end >= duration ? nil : max(0, end) }
        let inside = { (span: TimeSpan) in TimeSpan(start: max(0, span.start), end: min(duration, span.end)) }
        edit.cuts = Self.union(cuts.map(inside).filter { $0.length > 0 })
        edit.speeds = speeds.map { SpeedSpan(span: inside($0.span), rate: $0.rate) }.filter { $0.span.length > 0 }
        edit.zooms = zooms.map { zoom in
            var zoom = zoom
            zoom.span = inside(zoom.span)
            return zoom
        }
        .filter { $0.span.length >= ZoomSegment.shortest - 1e-9 }
        guard edit.trimEnd.map({ $0 > edit.trimStart }) ?? true,
            StudioTimeMap(edit: edit, duration: duration).outputDuration >= Self.shortestOutput
        else { return nil }
        return edit
    }

    /// Spans joined where they overlap or touch, in order.
    static func union(_ spans: [TimeSpan]) -> [TimeSpan] {
        var joined: [TimeSpan] = []
        for span in spans.filter({ $0.length > 0 }).sorted(by: { $0.start < $1.start }) {
            if let last = joined.last, span.start <= last.end {
                joined[joined.count - 1].end = max(last.end, span.end)
            } else {
                joined.append(span)
            }
        }
        return joined
    }

    /// Zooms with `span` taken out of them, shortening one it overlaps and dropping one left too short; a zoom
    /// `span` falls inside keeps its longer side.
    static func removing(_ span: TimeSpan, from zooms: [ZoomSegment]) -> [ZoomSegment] {
        zooms.compactMap { zoom -> ZoomSegment? in
            guard zoom.span.start < span.end, zoom.span.end > span.start else { return zoom }
            let before = TimeSpan(start: zoom.span.start, end: min(zoom.span.end, span.start))
            let after = TimeSpan(start: max(zoom.span.start, span.end), end: zoom.span.end)
            var kept = zoom
            kept.span = before.length >= after.length ? before : after
            return kept.span.length >= ZoomSegment.shortest ? kept : nil
        }
    }

    /// Sped-up sections with `span` taken out of them, splitting one it falls inside.
    static func removing(_ span: TimeSpan, from speeds: [SpeedSpan]) -> [SpeedSpan] {
        speeds.flatMap { speed -> [SpeedSpan] in
            var left = [SpeedSpan]()
            if speed.span.start < span.start {
                left.append(
                    SpeedSpan(
                        span: TimeSpan(start: speed.span.start, end: min(speed.span.end, span.start)), rate: speed.rate)
                )
            }
            if speed.span.end > span.end {
                left.append(
                    SpeedSpan(
                        span: TimeSpan(start: max(speed.span.start, span.end), end: speed.span.end), rate: speed.rate))
            }
            return left
        }
    }
}

/// Where each moment of a recording lands in the output of an edit, and back.
///
/// The output is the kept recording, in order: one segment per stretch of recording time between two edit
/// boundaries, played at its speed. A recording moment that was trimmed or cut has no output time.
public struct StudioTimeMap: Sendable, Equatable {
    public struct Segment: Sendable, Equatable {
        /// The recording time it plays.
        public var source: TimeSpan
        /// Output time at which it starts.
        public var outputStart: Double
        /// Seconds of recording per second of output.
        public var rate: Double

        public var outputEnd: Double { outputStart + source.length / rate }
    }

    public let segments: [Segment]
    public let outputDuration: Double

    public init(edit: StudioEdit, duration: Double) {
        let start = min(max(0, edit.trimStart), duration)
        let end = max(start, edit.trimEnd(in: duration))
        let cuts = StudioEdit.union(edit.cuts)
        // Every moment the speed or the kept state may change.
        var bounds = Set([start, end])
        for cut in cuts { bounds.formUnion([cut.start, cut.end]) }
        for speed in edit.speeds { bounds.formUnion([speed.span.start, speed.span.end]) }
        let points = bounds.filter { $0 >= start && $0 <= end }.sorted()
        var segments: [Segment] = []
        var output = 0.0
        for (from, to) in zip(points, points.dropFirst()) where to > from {
            let middle = (from + to) / 2
            if cuts.contains(where: { $0.start <= middle && middle < $0.end }) { continue }
            let rate = edit.speeds.first { $0.span.start <= middle && middle < $0.span.end }?.rate ?? 1
            if var last = segments.last, last.source.end == from, last.rate == rate {
                last.source.end = to
                segments[segments.count - 1] = last
            } else {
                segments.append(Segment(source: TimeSpan(start: from, end: to), outputStart: output, rate: rate))
            }
            output = segments[segments.count - 1].outputEnd
        }
        self.segments = segments
        outputDuration = output
    }

    /// The output time showing recording time `source`, or nil when that moment was trimmed or cut.
    public func output(at source: Double) -> Double? {
        guard let segment = segments.first(where: { $0.source.start <= source && source < $0.source.end }) else {
            return nil
        }
        return segment.outputStart + (source - segment.source.start) / segment.rate
    }

    /// The recording time shown at output time `output`, kept inside the output.
    public func source(at output: Double) -> Double {
        guard let first = segments.first, let last = segments.last else { return 0 }
        if output <= 0 { return first.source.start }
        guard let segment = segments.last(where: { $0.outputStart <= output }), output < last.outputEnd else {
            return last.source.end
        }
        return min(segment.source.end, segment.source.start + (output - segment.outputStart) * segment.rate)
    }

    /// The output spans that play any of recording span `[start, end)`, joined where they meet. A mark shown from
    /// `start` to `end` in the recording is shown in exactly these spans of the output.
    public func outputSpans(from start: Double, to end: Double) -> [TimeSpan] {
        var spans: [TimeSpan] = []
        for segment in segments {
            let from = max(start, segment.source.start), to = min(end, segment.source.end)
            guard to > from else { continue }
            let span = TimeSpan(
                start: segment.outputStart + (from - segment.source.start) / segment.rate,
                end: segment.outputStart + (to - segment.source.start) / segment.rate)
            if let last = spans.last, abs(last.end - span.start) < 1e-9 {
                spans[spans.count - 1].end = span.end
            } else {
                spans.append(span)
            }
        }
        return spans
    }

    /// The marks on the output's clock: each mark once for every output span that plays it, with the same id so
    /// its look stays the same. A mark no part of the output plays is left out.
    public func mapped(_ annotations: RecordingAnnotations) -> RecordingAnnotations {
        var mapped = annotations
        mapped.marks = annotations.marks.flatMap { timed in
            outputSpans(from: timed.start, to: timed.end ?? .infinity).map { span in
                var copy = timed
                copy.start = span.start
                copy.end = span.end >= outputDuration && timed.end == nil ? nil : span.end
                return copy
            }
        }
        return mapped
    }
}
