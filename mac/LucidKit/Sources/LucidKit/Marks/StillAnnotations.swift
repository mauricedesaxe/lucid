import Foundation

/// A point on a screenshot, as fractions of its width and height from the top-left corner.
public struct NormalizedPoint: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    /// The same point moved inside the screenshot.
    public var clamped: NormalizedPoint {
        NormalizedPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
    }
}

/// A rectangle on a screenshot, as fractions of its width and height, with y counted down from the top.
public struct NormalizedRect: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// The rectangle spanning two corners given in any order.
    public init(corner a: NormalizedPoint, _ b: NormalizedPoint) {
        self.init(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    /// The smallest rectangle holding every point.
    public init(bounding points: [NormalizedPoint]) {
        let xs = points.map(\.x)
        let ys = points.map(\.y)
        let minX = xs.min() ?? 0
        let minY = ys.min() ?? 0
        self.init(x: minX, y: minY, width: (xs.max() ?? 0) - minX, height: (ys.max() ?? 0) - minY)
    }

    public var maxX: Double { x + width }
    public var maxY: Double { y + height }

    /// In pixels of an image of `size`, y down from the top.
    public func pixels(in size: PixelSize) -> CGRect {
        CGRect(
            x: x * Double(size.width), y: y * Double(size.height), width: width * Double(size.width),
            height: height * Double(size.height))
    }

    public func contains(_ point: NormalizedPoint, margin: Double = 0) -> Bool {
        point.x >= x - margin && point.x <= maxX + margin && point.y >= y - margin && point.y <= maxY + margin
    }
}

/// What a mark draws.
public enum MarkKind: String, Codable, CaseIterable, Sendable {
    case arrow
    case box
    case circle
    /// A freehand stroke.
    case ink
    case highlight
    /// A numbered step badge.
    case step
    case text
    /// Hides what is under it; burned into the pixels before anything is exported.
    case mask
}

/// How a mask hides what is under it.
public enum MaskStyle: String, Codable, CaseIterable, Sendable {
    case solid
    case pixelate
}

/// What a mark draws, with the fields its kind needs and no others.
public enum MarkShape: Hashable, Sendable {
    case arrow(tail: NormalizedPoint, head: NormalizedPoint)
    case box(NormalizedRect)
    case circle(NormalizedRect)
    /// A freehand stroke, in drawing order.
    case ink(InkStroke)
    case highlight(NormalizedRect)
    case step(NormalizedRect, number: StepNumber)
    /// One line of text; the box's height sets the font size.
    case text(NormalizedRect, String)
    case mask(NormalizedRect, MaskStyle)
}

/// An ink stroke: two or more points.
public struct InkStroke: Codable, Hashable, Sendable {
    public private(set) var points: [NormalizedPoint]

    public init?(_ points: [NormalizedPoint]) {
        guard points.count >= 2 else { return nil }
        self.points = points
    }

    public init(from decoder: Decoder) throws {
        let points = try decoder.singleValueContainer().decode([NormalizedPoint].self)
        guard let stroke = InkStroke(points) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "ink has at least two points"))
        }
        self = stroke
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(points)
    }

    func map(_ transform: (NormalizedPoint) -> NormalizedPoint) -> InkStroke {
        var copy = self
        copy.points = points.map(transform)
        return copy
    }
}

/// A step badge's number, from 1.
public struct StepNumber: Codable, Hashable, Sendable {
    public let value: Int

    public init?(_ value: Int) {
        guard value >= 1 else { return nil }
        self.value = value
    }

    public init(from decoder: Decoder) throws {
        guard let number = StepNumber(try decoder.singleValueContainer().decode(Int.self)) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "a step number starts at 1"))
        }
        self = number
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

/// An arrow's two points, stored as a JSON array of exactly two.
struct ArrowPoints: Codable {
    var tail: NormalizedPoint
    var head: NormalizedPoint

    init(tail: NormalizedPoint, head: NormalizedPoint) {
        self.tail = tail
        self.head = head
    }

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        tail = try container.decode(NormalizedPoint.self)
        head = try container.decode(NormalizedPoint.self)
        guard container.isAtEnd else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "an arrow has exactly two points")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(tail)
        try container.encode(head)
    }
}

/// One mark on a screenshot. All geometry is in fractions of the screenshot's size, so marks survive any export size.
public struct StillMark: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var shape: MarkShape
    public var color: RGBA
    /// Stroke width as a fraction of the screenshot's shorter side.
    public var lineWidth: Double
    /// A private note about the mark; never drawn.
    public var note: String?

    public init(
        id: UUID = UUID(), shape: MarkShape, color: RGBA, lineWidth: Double = StillMark.defaultLineWidth,
        note: String? = nil
    ) {
        self.id = id
        self.shape = shape
        self.color = color
        self.lineWidth = lineWidth
        self.note = note
    }

    public static let defaultLineWidth = 0.006

    public var kind: MarkKind {
        switch shape {
        case .arrow: .arrow
        case .box: .box
        case .circle: .circle
        case .ink: .ink
        case .highlight: .highlight
        case .step: .step
        case .text: .text
        case .mask: .mask
        }
    }

    /// The mark's bounding box. For a box, circle, highlight, mask or step it is the shape itself; for text it is
    /// where the text sits; for an arrow or ink it spans their points.
    public var box: NormalizedRect {
        switch shape {
        case .arrow(let tail, let head): NormalizedRect(corner: tail, head)
        case .ink(let stroke): NormalizedRect(bounding: stroke.points)
        case .box(let rect), .circle(let rect), .highlight(let rect), .step(let rect, _), .text(let rect, _),
            .mask(let rect, _):
            rect
        }
    }

    /// An arrow's tail and head, or an ink stroke's points; empty for every other kind.
    public var points: [NormalizedPoint] {
        switch shape {
        case .arrow(let tail, let head): [tail, head]
        case .ink(let stroke): stroke.points
        default: []
        }
    }

    public var text: String? {
        if case .text(_, let words) = shape { words } else { nil }
    }

    public var number: Int? {
        if case .step(_, let number) = shape { number.value } else { nil }
    }

    public var mask: MaskStyle? {
        if case .mask(_, let style) = shape { style } else { nil }
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, box, points, color, lineWidth, text, number, mask, note
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        color = try container.decode(UnitColor.self, forKey: .color).rgba
        lineWidth = try container.decode(LineWidth.self, forKey: .lineWidth).value
        note = try container.decodeIfPresent(String.self, forKey: .note)
        let rect = { try container.decode(NormalizedRect.self, forKey: .box) }
        shape =
            switch try container.decode(MarkKind.self, forKey: .kind) {
            case .arrow:
                try container.decode(ArrowPoints.self, forKey: .points).shape
            case .ink: .ink(try container.decode(InkStroke.self, forKey: .points))
            case .box: .box(try rect())
            case .circle: .circle(try rect())
            case .highlight: .highlight(try rect())
            case .step: .step(try rect(), number: try container.decode(StepNumber.self, forKey: .number))
            case .text: .text(try rect(), try container.decode(String.self, forKey: .text))
            case .mask: .mask(try rect(), try container.decode(MaskStyle.self, forKey: .mask))
            }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encode(box, forKey: .box)
        try container.encode(color, forKey: .color)
        try container.encode(lineWidth, forKey: .lineWidth)
        try container.encodeIfPresent(note, forKey: .note)
        switch shape {
        case .arrow(let tail, let head): try container.encode(ArrowPoints(tail: tail, head: head), forKey: .points)
        case .ink(let stroke): try container.encode(stroke, forKey: .points)
        case .step(_, let number): try container.encode(number, forKey: .number)
        case .text(_, let words): try container.encode(words, forKey: .text)
        case .mask(_, let style): try container.encode(style, forKey: .mask)
        case .box, .circle, .highlight: break
        }
    }

    /// The same mark moved by `dx`, `dy`, stopped at the screenshot's edges.
    public func moved(dx: Double, dy: Double) -> StillMark {
        let bounds = box
        let dx = min(max(dx, -bounds.x), 1 - bounds.maxX)
        let dy = min(max(dy, -bounds.y), 1 - bounds.maxY)
        let point = { (p: NormalizedPoint) in NormalizedPoint(x: p.x + dx, y: p.y + dy).clamped }
        let rect = { (r: NormalizedRect) in
            NormalizedRect(
                x: min(max(r.x + dx, 0), 1 - r.width), y: min(max(r.y + dy, 0), 1 - r.height), width: r.width,
                height: r.height)
        }
        var copy = self
        copy.shape =
            switch shape {
            case .arrow(let tail, let head): .arrow(tail: point(tail), head: point(head))
            case .ink(let stroke): .ink(stroke.map(point))
            case .box(let r): .box(rect(r))
            case .circle(let r): .circle(rect(r))
            case .highlight(let r): .highlight(rect(r))
            case .step(let r, let number): .step(rect(r), number: number)
            case .text(let r, let words): .text(rect(r), words)
            case .mask(let r, let style): .mask(rect(r), style)
            }
        return copy
    }
}

extension ArrowPoints {
    var shape: MarkShape { .arrow(tail: tail, head: head) }
}

/// A point whose coordinates are read only from 0 to 1.
extension NormalizedPoint {
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            x: try container.decode(UnitValue.self, forKey: .x).value,
            y: try container.decode(UnitValue.self, forKey: .y).value)
    }

    enum CodingKeys: String, CodingKey { case x, y }
}

/// A rectangle read only when it lies inside the screenshot.
extension NormalizedRect {
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let value = { (key: CodingKeys) in try container.decode(UnitValue.self, forKey: key).value }
        self.init(x: try value(.x), y: try value(.y), width: try value(.width), height: try value(.height))
        // The far edges may pass 1 by rounding in x + width, no more.
        _ = try UnitValue(maxX, slack: 1e-9, at: decoder)
        _ = try UnitValue(maxY, slack: 1e-9, at: decoder)
    }

    enum CodingKeys: String, CodingKey { case x, y, width, height }
}

/// A number from 0 to 1.
struct UnitValue: Decodable {
    let value: Double

    init(_ value: Double, slack: Double = 0, at decoder: Decoder) throws {
        guard (0.0...(1 + slack)).contains(value) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "\(value) is not between 0 and 1"))
        }
        self.value = value
    }

    init(from decoder: Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(Double.self), at: decoder)
    }
}

/// A colour whose components are each read only from 0 to 1.
struct UnitColor: Decodable {
    let rgba: RGBA

    enum CodingKeys: String, CodingKey { case red, green, blue, alpha }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let channel = { (key: CodingKeys) in try container.decode(UnitValue.self, forKey: key).value }
        rgba = RGBA(
            red: try channel(.red), green: try channel(.green), blue: try channel(.blue), alpha: try channel(.alpha))
    }
}

/// A stroke width above 0 and at most 1.
struct LineWidth: Decodable {
    let value: Double

    init(from decoder: Decoder) throws {
        let value = try UnitValue(from: decoder).value
        guard value > 0 else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "a line width is above 0"))
        }
        self.value = value
    }
}

/// The screenshot a set of marks belongs to.
public struct AnnotatedImage: Codable, Hashable, Sendable {
    /// The PNG's file name.
    public var name: String
    public var width: Int
    public var height: Int

    public init(name: String, width: Int, height: Int) {
        self.name = name
        self.width = width
        self.height = height
    }

    public var size: PixelSize { PixelSize(width: width, height: height) }
}

/// The marks on one screenshot, saved as `<name>.annotations.json` beside its PNG. The format is documented in
/// docs/annotations.md; `version` goes up whenever the format changes.
public struct StillAnnotations: Codable, Hashable, Sendable {
    public static let schema = "lucid.annotations"
    public static let currentVersion = 1

    public var version: Int
    public var image: AnnotatedImage
    /// Drawn in order, last on top; masks are always applied first, underneath every other mark.
    public var marks: [StillMark]

    public init(image: AnnotatedImage, marks: [StillMark] = []) {
        version = Self.currentVersion
        self.image = image
        self.marks = marks
    }

    enum CodingKeys: String, CodingKey {
        case schema, version, image, marks
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try container.decode(String.self, forKey: .schema)
        guard schema == Self.schema else {
            throw DecodingError.dataCorruptedError(
                forKey: .schema, in: container, debugDescription: "Not a Lucid annotations file: schema is \(schema)")
        }
        version = try container.decode(Int.self, forKey: .version)
        guard version == Self.currentVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .version, in: container,
                debugDescription:
                    "Annotations version \(version) is not supported; this Lucid reads version \(Self.currentVersion)")
        }
        image = try container.decode(AnnotatedImage.self, forKey: .image)
        marks = try container.decode([StillMark].self, forKey: .marks)
        guard Set(marks.map(\.id)).count == marks.count else {
            throw DecodingError.dataCorruptedError(
                forKey: .marks, in: container, debugDescription: "Two marks share an id")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.schema, forKey: .schema)
        try container.encode(version, forKey: .version)
        try container.encode(image, forKey: .image)
        try container.encode(marks, forKey: .marks)
    }

    /// Pretty-printed with sorted keys, so the same marks always give the same bytes.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> StillAnnotations {
        try JSONDecoder().decode(StillAnnotations.self, from: data)
    }

    /// Where the marks for the PNG at `imageURL` are saved: "<name>.annotations.json" in the same folder.
    public static func url(for imageURL: URL) -> URL {
        imageURL.deletingPathExtension().appendingPathExtension("annotations.json")
    }

    /// The marks saved beside `imageURL`; nil when there is no file. Throws when a file is there but cannot be read.
    public static func read(for imageURL: URL) throws -> StillAnnotations? {
        let url = url(for: imageURL)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try decode(Data(contentsOf: url))
    }

    /// Writes the marks beside `imageURL`, replacing the file in one step.
    public func write(for imageURL: URL) throws {
        try encoded().write(to: Self.url(for: imageURL), options: .atomic)
    }
}
