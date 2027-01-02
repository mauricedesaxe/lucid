import CoreGraphics
import Foundation

/// A mark on a recording: a still mark shown for a span of recording time.
///
/// Its geometry is in fractions of the recorded picture, as a still mark's is of a screenshot. `source` says where
/// that picture sat on screen when the mark was made; it is absent for a mark drawn on the finished video.
public struct TimedMark: Codable, Hashable, Sendable, Identifiable {
    public var mark: StillMark
    /// Seconds of recording time at which the mark appears.
    public var start: Double
    /// Seconds of recording time at which it goes; nil keeps it to the end of the recording.
    public var end: Double?
    /// Where the recorded picture sat on screen, in global points from the top-left of the main display.
    public var source: SourceRect?
    /// The studio revision (project.json) shown when the mark was placed or last moved in the studio, 0 before any
    /// edit; nil for a mark drawn while recording. Its times stay recording time, so every revision shows it where
    /// the output plays them.
    public var revision: Int?

    public var id: UUID { mark.id }

    public init(mark: StillMark, start: Double, end: Double? = nil, source: SourceRect? = nil, revision: Int? = nil) {
        self.mark = mark
        self.start = start
        self.end = end
        self.source = source
        self.revision = revision
    }

    /// True when the mark shows at any moment of `[from, to)`, the span a video frame is on screen.
    public func isShown(from: Double, to: Double) -> Bool {
        let shownUntil = end ?? .infinity
        guard to > from else { return start <= from && shownUntil > from }
        return start < to && shownUntil > from
    }

    enum CodingKeys: String, CodingKey { case start, end, source, revision }

    public init(from decoder: Decoder) throws {
        mark = try StillMark(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        start = try container.decode(RecordingSeconds.self, forKey: .start).value
        end = try container.decodeIfPresent(RecordingSeconds.self, forKey: .end)?.value
        source = try container.decodeIfPresent(SourceRect.self, forKey: .source)
        revision = try container.decodeIfPresent(Int.self, forKey: .revision)
        if let revision, revision < 0 {
            throw DecodingError.dataCorruptedError(
                forKey: .revision, in: container, debugDescription: "a revision is numbered from 0")
        }
        if let end, end < start {
            throw DecodingError.dataCorruptedError(
                forKey: .end, in: container, debugDescription: "a mark ends before it starts")
        }
    }

    public func encode(to encoder: Encoder) throws {
        try mark.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(start, forKey: .start)
        try container.encodeIfPresent(end, forKey: .end)
        try container.encodeIfPresent(source, forKey: .source)
        try container.encodeIfPresent(revision, forKey: .revision)
    }
}

/// A rectangle on screen in global points, y counted down from the top of the main display.
public struct SourceRect: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(_ rect: CGRect) {
        x = rect.minX
        y = rect.minY
        width = rect.width
        height = rect.height
    }

    public var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    enum CodingKeys: String, CodingKey { case x, y, width, height }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        x = try container.decode(Double.self, forKey: .x)
        y = try container.decode(Double.self, forKey: .y)
        width = try container.decode(Double.self, forKey: .width)
        height = try container.decode(Double.self, forKey: .height)
        guard width > 0, height > 0, [x, y, width, height].allSatisfy(\.isFinite) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "a source rectangle has a size"))
        }
    }

    /// A rectangle on screen as fractions of this one, kept to its part inside; nil when none of it is inside.
    public func normalized(_ screen: CGRect) -> NormalizedRect? {
        let inside = screen.standardized.intersection(rect)
        guard !inside.isNull, inside.width > 0, inside.height > 0 else { return nil }
        return NormalizedRect(
            x: (inside.minX - x) / width, y: (inside.minY - y) / height, width: inside.width / width,
            height: inside.height / height)
    }

    /// A point on screen as a fraction of this rectangle, moved inside it.
    public func normalized(_ point: CGPoint) -> NormalizedPoint {
        NormalizedPoint(x: (point.x - x) / width, y: (point.y - y) / height).clamped
    }
}

/// Seconds of recording time: finite and not negative.
struct RecordingSeconds: Decodable {
    let value: Double

    init(from decoder: Decoder) throws {
        value = try decoder.singleValueContainer().decode(Double.self)
        guard value.isFinite, value >= 0 else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "\(value) is not a time in the recording"))
        }
    }
}

/// The video a recording's marks belong to.
public struct AnnotatedVideo: Codable, Hashable, Sendable {
    /// The video's file name in the recording's folder.
    public var name: String
    public var width: Int
    public var height: Int

    public init(name: String, width: Int, height: Int) {
        self.name = name
        self.width = width
        self.height = height
    }
}

/// The marks on one recording, saved as `annotations.json` in its folder: ink drawn while recording and areas
/// to redact. The format is documented in docs/annotations.md.
public struct RecordingAnnotations: Codable, Hashable, Sendable {
    public static let fileName = "annotations.json"

    public var version: Int
    public var video: AnnotatedVideo
    /// Drawn in order, last on top; masks are always applied first, underneath every other mark.
    public var marks: [TimedMark]

    public init(video: AnnotatedVideo, marks: [TimedMark] = []) {
        version = StillAnnotations.currentVersion
        self.video = video
        self.marks = marks
    }

    enum CodingKeys: String, CodingKey { case schema, version, video, marks }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try container.decode(String.self, forKey: .schema)
        guard schema == StillAnnotations.schema else {
            throw DecodingError.dataCorruptedError(
                forKey: .schema, in: container, debugDescription: "Not a Lucid annotations file: schema is \(schema)")
        }
        version = try container.decode(Int.self, forKey: .version)
        guard version == StillAnnotations.currentVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .version, in: container, debugDescription: "Annotations version \(version) is not supported")
        }
        video = try container.decode(AnnotatedVideo.self, forKey: .video)
        marks = try container.decode([TimedMark].self, forKey: .marks)
        guard Set(marks.map(\.id)).count == marks.count else {
            throw DecodingError.dataCorruptedError(
                forKey: .marks, in: container, debugDescription: "Two marks share an id")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(StillAnnotations.schema, forKey: .schema)
        try container.encode(version, forKey: .version)
        try container.encode(video, forKey: .video)
        try container.encode(marks, forKey: .marks)
    }

    /// The marks shown at any moment of `[from, to)`, masks first, then the rest in order.
    public func marks(from: Double, to: Double) -> [StillMark] {
        let shown = marks.filter { $0.isShown(from: from, to: to) }.map(\.mark)
        return shown.filter { $0.kind == .mask } + shown.filter { $0.kind != .mask }
    }

    /// The marks a still of the recording at `time` carries, when the frame it shows starts at `actual`: every mask
    /// shown from the earlier of the two to `frameLength` past the later, and the other marks shown at `time`, as the
    /// export shows them then. A frame may be held for seconds, so only masks take the wider span.
    public func marks(atStill time: Double, frameAt actual: Double, frameLength: Double) -> [StillMark] {
        let masks = marks(from: min(time, actual), to: max(time, actual) + frameLength).filter { $0.kind == .mask }
        return masks + marks(from: time, to: time).filter { $0.kind != .mask }
    }

    /// Pretty-printed with sorted keys, so the same marks always give the same bytes.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> RecordingAnnotations {
        try JSONDecoder().decode(RecordingAnnotations.self, from: data)
    }

    /// The marks saved in a recording's folder; nil when there is no file. Throws when a file is there but cannot
    /// be read, so a recording whose masks are unknown is never exported.
    public static func read(in folder: URL) throws -> RecordingAnnotations? {
        let url = folder.appending(path: fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try decode(Data(contentsOf: url))
    }

    /// Writes the marks into a recording's folder, replacing the file in one step.
    public func write(in folder: URL) throws {
        try encoded().write(to: folder.appending(path: Self.fileName), options: .atomic)
    }
}
