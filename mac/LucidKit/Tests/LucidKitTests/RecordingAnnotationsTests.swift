import Foundation
import Testing

@testable import LucidKit

@Suite struct RecordingAnnotationsTests {
    /// The recording example in docs/annotations.md is the real format, and writing it back gives the same marks.
    @Test func theDocumentedRecordingExampleDecodesAndRoundTrips() throws {
        let doc = URL(filePath: #filePath).deletingLastPathComponent().appending(
            path: "../../../../docs/annotations.md"
        ).standardized
        let text = try String(contentsOf: doc, encoding: .utf8)
        let section = try #require(text.range(of: "## Recordings"))
        let start = try #require(text.range(of: "```json\n", range: section.upperBound..<text.endIndex))
        let end = try #require(text.range(of: "\n```", range: start.upperBound..<text.endIndex))
        let example = try RecordingAnnotations.decode(Data(text[start.upperBound..<end.lowerBound].utf8))
        #expect(example.marks.map(\.end) == [nil, 6.2, 4])
        #expect(example.marks[0].source == SourceRect(CGRect(x: 310, y: 180, width: 900, height: 588)))
        #expect(example.marks[2].source == nil)
        let again = try RecordingAnnotations.decode(try example.encoded())
        #expect(again == example)
        #expect(try again.encoded() == example.encoded())
        // Masks come first whatever their order, and only the marks on screen during the span are drawn.
        #expect(example.marks(from: 3, to: 3.1).map(\.kind) == [.mask, .mask, .ink])
        #expect(example.marks(from: 6.2, to: 6.3).map(\.kind) == [.mask])
    }

    @Test(arguments: [
        #""start" : -1"#, #""start" : 2, "end" : 1"#,
        #""start" : 0, "source" : { "x" : 0, "y" : 0, "width" : 0, "height" : 10 }"#,
    ])
    func aMarkWithImpossibleTimesOrSourceIsRefused(fields: String) throws {
        let json = """
            {"schema":"lucid.annotations","version":1,"video":{"name":"recording.mp4","width":10,"height":10},"marks":[
            {"id":"5D1E3B7A-0000-4000-8000-000000000001","kind":"box","box":{"x":0,"y":0,"width":0.5,"height":0.5},
            "color":{"red":1,"green":0,"blue":0,"alpha":1},"lineWidth":0.01,\(fields)}]}
            """
        #expect(throws: DecodingError.self) { try RecordingAnnotations.decode(Data(json.utf8)) }
    }
}

/// A still of a recording, as the editor's preview and keyframes.webp show it, carries the marks export.mp4 shows at
/// its time, even when the frame it shows is held for seconds, and every mask near it.
@Test func aStillShowsTheMarksOfItsTimeAndEveryMaskNearIt() {
    let ink = TimedMark(
        mark: StillMark(
            shape: .box(NormalizedRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)), color: RGBA(hex: 0xFF3B30)),
        start: 17, end: 45)
    let mask = TimedMark(
        mark: StillMark(
            shape: .mask(NormalizedRect(x: 0.5, y: 0.5, width: 0.2, height: 0.2), .solid), color: RGBA(hex: 0x1C1C1E)),
        start: 20, end: 40)
    let annotations = RecordingAnnotations(
        video: AnnotatedVideo(name: "recording.mp4", width: 10, height: 10), marks: [ink, mask])
    // The fixture recording's frames are 60 seconds apart, so its nominal frame lasts about 30 seconds.
    #expect(annotations.marks(atStill: 0, frameAt: 0, frameLength: 30) == [mask.mark])
    #expect(annotations.marks(atStill: 18, frameAt: 0, frameLength: 30) == [mask.mark, ink.mark])
    #expect(annotations.marks(atStill: 50, frameAt: 0, frameLength: 30) == [mask.mark])
    #expect(annotations.marks(atStill: 50, frameAt: 50, frameLength: 1.0 / 30).isEmpty)
}
