import AppKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import LucidKit

@MainActor
@Suite struct StillExportTests {
    func makeEditor(style: StillStyle) throws -> (StillEditorModel, CaptureLibrary, LucidKit.LibraryItem, () -> Void) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LucidKitTests-\(UUID().uuidString)")
        let library = CaptureLibrary(folder: folder)
        let fixture = try Fixture.load("window-export-csv")
        let item = try library.save(fixture.image, scale: fixture.scale, at: Date(timeIntervalSince1970: 1_798_815_903))
        let suite = "LucidKitTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let store = StillStyleStore(defaults: defaults)
        store.save(style)
        let model = StillEditorModel(item: item, library: library, store: store)
        return (
            model, library, item,
            {
                try? FileManager.default.removeItem(at: folder)
                defaults.removePersistentDomain(forName: suite)
            }
        )
    }

    @Test func exportSavesAStyledCopyBesideTheUntouchedOriginal() async throws {
        let (model, library, item, cleanup) = try makeEditor(style: StillStyle(aspect: .wide))
        defer { cleanup() }
        let originalBytes = try Data(contentsOf: item.url)
        let saved = try #require(await model.export())
        #expect(saved.url.lastPathComponent == item.name + " styled.png")
        #expect(try Data(contentsOf: item.url) == originalBytes)
        #expect(library.items.count == 2)
        let size = try #require(saved.pixelSize)
        #expect(abs(Double(size.width) / Double(size.height) - 16.0 / 9.0) < 0.002)
        let source = try #require(CGImageSourceCreateWithURL(saved.url as CFURL, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(properties[kCGImagePropertyDPIWidth] as? Int == 144)
        let second = try #require(await model.export())
        #expect(second.url.lastPathComponent == item.name + " styled 2.png")
    }

    @Test func copyPutsTheStyledPNGWithAlphaOnThePasteboard() async throws {
        let (model, _, _, cleanup) = try makeEditor(style: StillStyle(background: .transparent, aspect: .square))
        defer { cleanup() }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("LucidKitTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        await model.copy(to: pasteboard)
        let data = try #require(pasteboard.data(forType: .png))
        let image = try #require(
            CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(image.width == image.height)
        #expect(try #require(PixelBuffer(image)).pixel(x: 0, y: 0).a == 0)
        #expect(model.status?.hasPrefix("Copied") == true)
    }

    @Test func aMissingFileShowsAnErrorInsteadOfCrashing() throws {
        let library = CaptureLibrary(
            folder: FileManager.default.temporaryDirectory.appending(path: "LucidKitTests-\(UUID().uuidString)"))
        let gone = LucidKit.LibraryItem(url: library.folder.appending(path: "gone.png"), created: .now, pixelSize: nil)
        let model = StillEditorModel(
            item: gone, library: library,
            store: StillStyleStore(defaults: UserDefaults(suiteName: "LucidKitTests.\(UUID().uuidString)")!))
        #expect(model.failure?.contains("gone.png") == true)
        #expect(model.rendered == nil)
        #expect(!model.canRender)
    }
}
