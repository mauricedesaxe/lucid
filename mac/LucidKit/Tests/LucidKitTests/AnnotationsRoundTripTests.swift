import Foundation
import Testing

@testable import LucidKit

/// Builds annotation documents the way real ones look, widened to the format's edges: empty and unicode text,
/// coordinates at 0 and 1, boxes flush with an edge, long strokes, marks moved around by the editor's own code.
struct AnnotationsGenerator {
    var random: SeededGenerator

    static let strings = [
        "", "Text", "It's still grey.", "Export CSV", "café ✓ 日本語 🙂", "quote \" backslash \\ slash /",
        "line\nbreak\ttab",
        "\u{0}\u{1F}", String(repeating: "long ", count: 200), "👩🏽‍💻🏳️‍🌈", "e\u{301}",
    ]

    mutating func unit() -> Double {
        switch Int.random(in: 0..<10, using: &random) {
        case 0: 0
        case 1: 1
        case 2: 0.1 + 0.2 - 0.3 + 0.5
        case 3: Double.leastNonzeroMagnitude
        case 4: 1 - Double.ulpOfOne / 2
        default: Double.random(in: 0...1, using: &random)
        }
    }

    mutating func point() -> NormalizedPoint { NormalizedPoint(x: unit(), y: unit()) }

    mutating func rect() -> NormalizedRect {
        let x = unit()
        let y = unit()
        return NormalizedRect(x: x, y: y, width: unit() * (1 - x), height: unit() * (1 - y))
    }

    mutating func string() -> String {
        Bool.random(using: &random)
            ? Self.strings.randomElement(using: &random)!
            : String(
                (0..<Int.random(in: 0...40, using: &random)).map { _ in
                    Character(Unicode.Scalar(UInt32.random(in: 0x20...0x2FFF, using: &random)) ?? "x")
                })
    }

    mutating func color() -> RGBA {
        Bool.random(using: &random)
            ? MarkPalette.colors.randomElement(using: &random)!
            : RGBA(red: unit(), green: unit(), blue: unit(), alpha: unit())
    }

    mutating func mark() -> StillMark {
        let shape: MarkShape =
            switch MarkKind.allCases.randomElement(using: &random)! {
            case .arrow: .arrow(tail: point(), head: point())
            case .box: .box(rect())
            case .circle: .circle(rect())
            case .ink: .ink(InkStroke((0..<Int.random(in: 2...300, using: &random)).map { _ in point() })!)
            case .highlight: .highlight(rect())
            case .step: .step(rect(), number: StepNumber(Int.random(in: 1...Int.max, using: &random))!)
            case .text: .text(rect(), string())
            case .mask: .mask(rect(), MaskStyle.allCases.randomElement(using: &random)!)
            }
        var mark = StillMark(
            id: UUID(
                uuid: (0..<16).map { _ in UInt8.random(in: 0...255, using: &random) }.withUnsafeBytes {
                    $0.load(as: uuid_t.self)
                }),
            shape: shape, color: color(),
            lineWidth: Bool.random(using: &random)
                ? StillMark.defaultLineWidth : max(unit(), Double.leastNonzeroMagnitude),
            note: Bool.random(using: &random) ? string() : nil
        )
        // Moves the editor makes, including pushing a mark flush against an edge.
        for _ in 0..<Int.random(in: 0...3, using: &random) {
            mark = mark.moved(
                dx: Double.random(in: -2...2, using: &random), dy: Double.random(in: -2...2, using: &random))
        }
        return mark
    }

    mutating func document() -> StillAnnotations {
        let image = AnnotatedImage(
            name: string() + ".png", width: Int.random(in: 1...16384, using: &random),
            height: Int.random(in: 1...16384, using: &random))
        return StillAnnotations(image: image, marks: (0..<Int.random(in: 0...12, using: &random)).map { _ in mark() })
    }
}

@Suite struct AnnotationsRoundTripTests {
    static let seed: UInt64 = 0xA11_0CA7
    static let cases = 400

    /// Rule: reading annotations.json back gives exactly the marks that were written, and writing them again gives
    /// the same bytes.
    @Test func readingBackGivesWhatWasWritten() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LucidKitTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appending(path: "Lucid 2027-01-01 at 17.05.03.png")
        var generator = AnnotationsGenerator(random: SeededGenerator(seed: Self.seed))
        for index in 0..<Self.cases {
            let written = generator.document()
            try written.write(for: image)
            let bytes = try Data(contentsOf: StillAnnotations.url(for: image))
            let read = try #require(try StillAnnotations.read(for: image), "case \(index)")
            #expect(read == written, "case \(index) read back differently")
            #expect(try read.encoded() == bytes, "case \(index) wrote different bytes the second time")
            if read != written { break }
        }
    }

    @Test func theMarksFileSitsBesideThePNG() {
        let image = URL(filePath: "/tmp/Lucid/Lucid 2027-01-01 at 17.05.03.png")
        #expect(StillAnnotations.url(for: image).path == "/tmp/Lucid/Lucid 2027-01-01 at 17.05.03.annotations.json")
    }

    @Test func noFileReadsAsNoMarks() throws {
        #expect(
            try StillAnnotations.read(
                for: FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).png")) == nil)
    }

    static let valid = """
        {"schema":"lucid.annotations","version":1,"image":{"name":"a.png","width":10,"height":10},
         "marks":[{"id":"6F1C2C4E-3A0B-4D8F-9C1E-2B7A5D9E0F11","kind":"box","box":{"x":0.1,"y":0.1,"width":0.5,"height":0.5},
                   "color":{"red":1,"green":0,"blue":0,"alpha":1},"lineWidth":0.006}]}
        """

    @Test(arguments: [
        ("\"lucid.annotations\"", "\"something.else\""),
        ("\"version\":1", "\"version\":2"),
        ("\"width\":0.5,", "\"width\":0.95,"),
        ("\"kind\":\"box\"", "\"kind\":\"arrow\""),
        ("\"kind\":\"box\"", "\"kind\":\"step\""),
        ("\"kind\":\"box\"", "\"kind\":\"sticker\""),
        ("\"lineWidth\":0.006", "\"lineWidth\":0"),
        ("\"red\":1", "\"red\":2"),
        ("\"kind\":\"box\"", "\"kind\":\"step\",\"number\":0"),
        ("\"kind\":\"box\"", "\"kind\":\"arrow\",\"points\":[{\"x\":0,\"y\":0}]"),
        ("\"kind\":\"box\"", "\"kind\":\"arrow\",\"points\":[{\"x\":0,\"y\":0},{\"x\":1,\"y\":1},{\"x\":0,\"y\":1}]"),
        ("\"kind\":\"box\"", "\"kind\":\"ink\",\"points\":[{\"x\":0,\"y\":0}]"),
        ("\"kind\":\"box\"", "\"kind\":\"mask\",\"mask\":\"blur\""),
    ])
    func filesThatBreakTheSchemaAreRefused(change: (String, String)) throws {
        #expect(try StillAnnotations.decode(Data(Self.valid.utf8)).marks.count == 1)
        let broken = Self.valid.replacingOccurrences(of: change.0, with: change.1)
        #expect(throws: DecodingError.self) { try StillAnnotations.decode(Data(broken.utf8)) }
    }

    /// Each kind reads its own fields; a field that belongs to another kind is ignored.
    @Test(arguments: [
        "\"kind\":\"step\",\"number\":1",
        "\"kind\":\"text\",\"text\":\"Hi\"",
        "\"kind\":\"mask\",\"mask\":\"pixelate\"",
        "\"kind\":\"box\",\"number\":0,\"mask\":\"blur\"",
    ])
    func eachKindReadsItsOwnFields(kind: String) throws {
        let changed = Self.valid.replacingOccurrences(of: "\"kind\":\"box\"", with: kind)
        #expect(try StillAnnotations.decode(Data(changed.utf8)).marks.count == 1)
    }

    @Test func twoMarksWithOneIdAreRefused() throws {
        let mark = StillMark(shape: .box(NormalizedRect(x: 0, y: 0, width: 1, height: 1)), color: RGBA(hex: 0xFF3B30))
        let data = try StillAnnotations(image: AnnotatedImage(name: "a.png", width: 1, height: 1), marks: [mark, mark])
            .encoded()
        #expect(throws: DecodingError.self) { try StillAnnotations.decode(data) }
    }

    /// The example in docs/annotations.md is the real format: it decodes, and it shows every kind of mark.
    @Test func theDocumentedExampleDecodes() throws {
        let doc = URL(filePath: #filePath).deletingLastPathComponent().appending(
            path: "../../../../docs/annotations.md"
        ).standardized
        let text = try String(contentsOf: doc, encoding: .utf8)
        let start = try #require(text.range(of: "```json\n"))
        let end = try #require(text.range(of: "\n```", range: start.upperBound..<text.endIndex))
        let example = try StillAnnotations.decode(Data(text[start.upperBound..<end.lowerBound].utf8))
        #expect(Set(example.marks.map(\.kind)) == Set(MarkKind.allCases))
        #expect(Set(example.marks.compactMap(\.mask)) == Set(MaskStyle.allCases))
        #expect(example.version == StillAnnotations.currentVersion)
    }
}
