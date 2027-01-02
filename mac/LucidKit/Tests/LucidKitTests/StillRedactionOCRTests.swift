import AppKit
import Foundation
import ImageIO
import Testing
import Vision

@testable import LucidKit

/// The stage 1 gate for stills: no masked text in any export. The Export CSV fixture is a real Lucid capture
/// whose contact line holds an email address and a key-shaped string; both are masked, and every way a
/// screenshot leaves the renderer is read back with Apple Vision.
@MainActor
@Suite struct StillRedactionOCRTests {
    /// Where the email and key sit on the 1800 x 1176 fixture, with a few pixels to spare.
    static let emailMask = StillMark(
        shape: .mask(NormalizedRect(x: 0.118, y: 0.232, width: 0.254, height: 0.049), .solid),
        color: RGBA(hex: 0x1C1C1E))
    static let keyMask = StillMark(
        shape: .mask(NormalizedRect(x: 0.400, y: 0.232, width: 0.297, height: 0.049), .pixelate),
        color: RGBA(hex: 0x1C1C1E))
    /// Points at the button without covering its label.
    static let arrow = StillMark(
        shape: .arrow(tail: NormalizedPoint(x: 0.26, y: 0.38), head: NormalizedPoint(x: 0.16, y: 0.33)),
        color: RGBA(hex: 0xFF3B30)
    )
    static let marks = [arrow, emailMask, keyMask]

    /// Pieces of the masked strings; none may be read from any export.
    static let secrets = ["sam.example", "example.com", "@example", "sk_test", "51hx", "000000"]

    static func read(_ image: CGImage) async throws -> [String] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        return try await request.perform(on: image).compactMap { $0.topCandidates(1).first?.string }
    }

    static func leaks(_ lines: [String]) -> [String] {
        let text = lines.joined(separator: "\n").lowercased()
        return secrets.filter { text.contains($0) }
    }

    /// The button's own label, not the window title that also ends in "Export CSV".
    static func readsLabel(_ lines: [String]) -> Bool {
        lines.contains { $0.trimmingCharacters(in: .whitespaces) == "Export CSV" }
    }

    static func image(_ data: Data) throws -> CGImage {
        try #require(
            CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
    }

    @Test func visionReadsTheSecretsWhenNothingIsMasked() async throws {
        let fixture = try Fixture.load("window-export-csv")
        let lines = try await Self.read(fixture.image)
        #expect(
            Self.leaks(lines).count == Self.secrets.count,
            "Vision must read every secret on the unmasked fixture, or the gate proves nothing: \(lines)")
        let unmasked = try #require(
            StillRenderer.render(fixture.image, marks: [Self.arrow], scale: fixture.scale, style: .standard))
        #expect(!Self.leaks(try await Self.read(unmasked.image)).isEmpty)
    }

    @Test(arguments: [AspectPreset.auto, .xPost])
    func noExportCarriesMaskedText(aspect: AspectPreset) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LucidKitTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = CaptureLibrary(folder: folder)
        let fixture = try Fixture.load("window-export-csv")
        let item = try library.save(fixture.image, scale: fixture.scale, at: Date(timeIntervalSince1970: 1_798_815_903))
        let original = try Data(contentsOf: item.url)
        try StillAnnotations(
            image: AnnotatedImage(
                name: item.url.lastPathComponent, width: fixture.image.width, height: fixture.image.height),
            marks: Self.marks
        )
        .write(for: item.url)
        let suite = "LucidKitTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = StillStyleStore(defaults: defaults)
        store.save(StillStyle(aspect: aspect))
        let model = StillEditorModel(item: item, library: library, store: store)
        #expect(model.marks == Self.marks)

        var exports: [(String, CGImage)] = []
        let saved = try #require(await model.export())
        exports.append(("Export PNG", try Self.image(Data(contentsOf: saved.url))))

        let editorBoard = NSPasteboard(name: NSPasteboard.Name("LucidKitTests-\(UUID().uuidString)"))
        defer { editorBoard.releaseGlobally() }
        await model.copy(to: editorBoard)
        exports.append(("editor Copy", try Self.image(try #require(editorBoard.data(forType: .png)))))

        let libraryBoard = NSPasteboard(name: NSPasteboard.Name("LucidKitTests-\(UUID().uuidString)"))
        defer { libraryBoard.releaseGlobally() }
        try library.copy(item, to: libraryBoard)
        exports.append(("library Copy", try Self.image(try #require(libraryBoard.data(forType: .png)))))
        // The file itself is the unmasked original, so it must not ride along.
        #expect(libraryBoard.string(forType: .fileURL) == nil)

        // The library's own thumbnail code, asked for a size Vision can read.
        let thumbnail = try #require(
            await Thumbnail.load(item.url, maxPixelSize: 1800)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        exports.append(("library thumbnail", thumbnail))

        for (name, image) in exports {
            let lines = try await Self.read(image)
            #expect(Self.leaks(lines).isEmpty, "\(name) at \(aspect.rawValue) leaks masked text: \(lines)")
            #expect(Self.readsLabel(lines), "\(name) at \(aspect.rawValue) no longer reads Export CSV: \(lines)")
        }
        // Redaction makes new pixels; the original screenshot stays as it was.
        #expect(try Data(contentsOf: item.url) == original)
    }

    @Test func textReadingSkipsMaskedAreas() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LucidKitTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = CaptureLibrary(folder: folder)
        let fixture = try Fixture.load("window-export-csv")
        let item = try library.save(fixture.image, scale: fixture.scale)
        try StillAnnotations(
            image: AnnotatedImage(
                name: item.url.lastPathComponent, width: fixture.image.width, height: fixture.image.height),
            marks: Self.marks
        )
        .write(for: item.url)
        let lines = try await StillText.recognize(try StillMarkRenderer.redacted(at: item.url).image)
        #expect(Self.leaks(lines).isEmpty, "\(lines)")
        #expect(Self.readsLabel(lines), "\(lines)")
    }

    @Test func anUnreadableMarksFileHidesTheThumbnailAndRefusesCopy() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LucidKitTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = CaptureLibrary(folder: folder)
        let fixture = try Fixture.load("window-export-csv")
        let item = try library.save(fixture.image, scale: fixture.scale)
        try Data("{\"schema\":\"lucid.annotations\",\"version\":99}".utf8).write(
            to: StillAnnotations.url(for: item.url))
        #expect(await Thumbnail.load(item.url) == nil)
        let board = NSPasteboard(name: NSPasteboard.Name("LucidKitTests-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        #expect(throws: (any Error).self) { try library.copy(item, to: board) }
        #expect(board.data(forType: .png) == nil)
    }
}
