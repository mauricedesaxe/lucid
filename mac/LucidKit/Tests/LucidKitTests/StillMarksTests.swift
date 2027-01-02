import AppKit
import Foundation
import Testing

@testable import LucidKit

@MainActor
@Suite struct StillMarksTests {
    func makeEditor() throws -> (StillEditorModel, CaptureLibrary, LucidKit.LibraryItem, StillStyleStore, () -> Void) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LucidKitTests-\(UUID().uuidString)")
        let library = CaptureLibrary(folder: folder)
        let fixture = try Fixture.load("window-export-csv")
        let item = try library.save(fixture.image, scale: fixture.scale, at: Date(timeIntervalSince1970: 1_798_815_903))
        let suite = "LucidKitTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let store = StillStyleStore(defaults: defaults)
        let model = StillEditorModel(item: item, library: library, store: store)
        return (
            model, library, item, store,
            {
                try? FileManager.default.removeItem(at: folder)
                defaults.removePersistentDomain(forName: suite)
            }
        )
    }

    func drag(
        _ model: StillEditorModel, _ tool: MarkTool, from a: (Double, Double), to b: (Double, Double),
        via: [(Double, Double)] = []
    ) {
        model.tool = tool
        model.beginDrag(at: NormalizedPoint(x: a.0, y: a.1))
        for point in via { model.continueDrag(to: NormalizedPoint(x: point.0, y: point.1)) }
        model.endDrag(at: NormalizedPoint(x: b.0, y: b.1))
    }

    @Test func everyToolDrawsItsMarkAndTheMarksAreSavedBesideThePNG() throws {
        let (model, library, item, store, cleanup) = try makeEditor()
        defer { cleanup() }
        drag(model, .arrow, from: (0.3, 0.4), to: (0.15, 0.33))
        drag(model, .box, from: (0.05, 0.1), to: (0.35, 0.2))
        drag(model, .circle, from: (0.04, 0.29), to: (0.17, 0.37))
        drag(model, .ink, from: (0.05, 0.47), to: (0.25, 0.46), via: [(0.1, 0.45), (0.15, 0.44), (0.2, 0.45)])
        drag(model, .highlight, from: (0.05, 0.21), to: (0.58, 0.24))
        drag(model, .step, from: (0.2, 0.33), to: (0.2, 0.33))
        drag(model, .step, from: (0.5, 0.5), to: (0.5, 0.5))
        drag(model, .solidMask, from: (0.118, 0.232), to: (0.372, 0.281))
        drag(model, .pixelateMask, from: (0.4, 0.232), to: (0.697, 0.281))
        drag(model, .text, from: (0.21, 0.39), to: (0.21, 0.39))
        #expect(model.tool == .select)
        model.editSelected { if case .text(let box, _) = $0.shape { $0.shape = .text(box, "Still grey") } }
        model.editSelected { $0.note = "Button stays disabled" }

        #expect(
            model.marks.map(\.kind) == [.arrow, .box, .circle, .ink, .highlight, .step, .step, .mask, .mask, .text])
        #expect(model.marks.compactMap(\.number) == [1, 2])
        #expect(model.marks.compactMap(\.mask) == [.solid, .pixelate])
        #expect(model.marks[3].points.count == 5)
        let saved = try #require(try StillAnnotations.read(for: item.url))
        #expect(saved.marks == model.marks)
        #expect(saved.image == AnnotatedImage(name: item.url.lastPathComponent, width: 1800, height: 1176))
        #expect(saved.marks.last?.text == "Still grey")
        #expect(saved.marks.last?.note == "Button stays disabled")
        #expect(library.items.count == 1, "the marks file is not listed as a screenshot")
        #expect(library.marksRevision(for: item) > 0, "saved marks tell the library to redraw this thumbnail")

        let reopened = StillEditorModel(item: item, library: library, store: store)
        #expect(reopened.marks == model.marks)
    }

    @Test func strayClicksDrawNothingAndUndoAndDeleteWork() throws {
        let (model, _, item, _, cleanup) = try makeEditor()
        defer { cleanup() }
        drag(model, .box, from: (0.5, 0.5), to: (0.5005, 0.5005))
        drag(model, .arrow, from: (0.5, 0.5), to: (0.5, 0.5))
        #expect(model.marks.isEmpty)
        #expect(try StillAnnotations.read(for: item.url) == nil)

        drag(model, .box, from: (0.1, 0.1), to: (0.3, 0.3))
        drag(model, .circle, from: (0.5, 0.5), to: (0.7, 0.7))
        model.undo()
        #expect(model.marks.map(\.kind) == [.box])
        model.tool = .select
        model.beginDrag(at: NormalizedPoint(x: 0.2, y: 0.2))
        model.endDrag(at: NormalizedPoint(x: 0.2, y: 0.2))
        #expect(model.selectedMark?.kind == .box)
        model.deleteSelected()
        #expect(model.marks.isEmpty)
        #expect(try StillAnnotations.read(for: item.url)?.marks == [])
    }

    /// Every drag whose ends are up to 8 pixels apart each way, or a long way apart, for each shape tool: a shape is
    /// kept only when it is at least 4 pixels each way, an arrow only when it is at least 6 pixels long.
    @Test func aDragTooSmallToShowAddsNoMark() throws {
        let (model, _, _, _, cleanup) = try makeEditor()
        defer { cleanup() }
        let (width, height) = (Double(model.imageSize.width), Double(model.imageSize.height))
        let offsets = [-100] + Array(-8...8) + [100]
        for tool in [MarkTool.highlight, .box, .circle, .solidMask, .pixelateMask, .arrow] {
            for dx in offsets {
                for dy in offsets {
                    drag(model, tool, from: (0.5, 0.5), to: (0.5 + Double(dx) / width, 0.5 + Double(dy) / height))
                    let kept =
                        tool == .arrow ? Double(dx * dx + dy * dy).squareRoot() >= 6 : abs(dx) >= 4 && abs(dy) >= 4
                    #expect(model.marks.count == (kept ? 1 : 0), "\(tool) dragged \(dx), \(dy) pixels")
                    if kept { model.undo() }
                }
            }
        }
    }

    @Test func movingAMarkStopsAtTheEdgeAndStillSavesAReadableFile() throws {
        let (model, _, item, _, cleanup) = try makeEditor()
        defer { cleanup() }
        drag(model, .box, from: (0.1, 0.1), to: (0.3, 0.4))
        drag(model, .select, from: (0.2, 0.2), to: (5, 5))
        let box = try #require(model.marks.first?.box)
        #expect(abs(box.maxX - 1) < 1e-9 && abs(box.maxY - 1) < 1e-9)
        #expect(try StillAnnotations.read(for: item.url)?.marks == model.marks)
    }

    @Test func anUnreadableMarksFileIsLeftAloneAndBlocksExport() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LucidKitTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = CaptureLibrary(folder: folder)
        let fixture = try Fixture.load("window-export-csv")
        let item = try library.save(fixture.image, scale: fixture.scale)
        let garbage = Data("{\"schema\":\"lucid.annotations\",\"version\":2}".utf8)
        try garbage.write(to: StillAnnotations.url(for: item.url))
        let defaults = try #require(UserDefaults(suiteName: "LucidKitTests.\(UUID().uuidString)"))
        let model = StillEditorModel(item: item, library: library, store: StillStyleStore(defaults: defaults))
        #expect(!model.canMark)
        #expect(model.marksProblem != nil)
        drag(model, .box, from: (0.1, 0.1), to: (0.3, 0.3))
        #expect(model.marks.isEmpty)
        #expect(await model.export() == nil)
        #expect(library.items.count == 1)
        #expect(try Data(contentsOf: StillAnnotations.url(for: item.url)) == garbage)
    }

    @Test func savingMarksRedrawsOnlyThatScreenshotsThumbnail() throws {
        let (model, library, item, _, cleanup) = try makeEditor()
        defer { cleanup() }
        let fixture = try Fixture.load("window-export-csv")
        let other = try library.save(
            fixture.image, scale: fixture.scale, at: Date(timeIntervalSince1970: 1_798_815_999))
        drag(model, .box, from: (0.1, 0.1), to: (0.3, 0.3))
        let before = library.marksRevision(for: item)
        drag(model, .circle, from: (0.5, 0.5), to: (0.7, 0.7))
        #expect(library.marksRevision(for: item) > before)
        #expect(library.marksRevision(for: other) == 0)
    }

    @Test func deletingAScreenshotTakesItsMarksToo() throws {
        let (model, library, item, _, cleanup) = try makeEditor()
        defer { cleanup() }
        drag(model, .box, from: (0.1, 0.1), to: (0.3, 0.3))
        let marks = StillAnnotations.url(for: item.url)
        #expect(FileManager.default.fileExists(atPath: marks.path))
        let trashed = try library.delete(item)
        #expect(!FileManager.default.fileExists(atPath: marks.path))
        if let trashed {
            try? FileManager.default.removeItem(at: trashed)
            try? FileManager.default.removeItem(
                at: trashed.deletingLastPathComponent().appending(path: marks.lastPathComponent))
        }
    }

    @Test func masksReplaceEveryPixelTheyCover() throws {
        let fixture = try Fixture.load("window-export-csv")
        let size = PixelSize(width: fixture.image.width, height: fixture.image.height)
        let solid = StillRedactionOCRTests.emailMask
        let pixelate = StillRedactionOCRTests.keyMask
        let burned = try #require(StillMarkRenderer.burn([solid, pixelate], into: fixture.image))
        let pixels = try #require(PixelBuffer(burned.image))
        let original = try #require(PixelBuffer(fixture.image))
        let solidArea = try #require(StillMarkRenderer.maskPixels(solid.box, in: size))
        for y in solidArea.y..<(solidArea.y + solidArea.height) {
            for x in solidArea.x..<(solidArea.x + solidArea.width) {
                #expect(pixels.pixel(x: x, y: y) == StillMarkRenderer.solidMaskColor)
            }
        }
        let area = try #require(StillMarkRenderer.maskPixels(pixelate.box, in: size))
        let block = StillMarkRenderer.blockSize(for: area, in: size)
        #expect(block >= area.height / 3)
        // Every block is one colour.
        for top in stride(from: area.y, to: area.y + area.height, by: block) {
            for left in stride(from: area.x, to: area.x + area.width, by: block) {
                let first = pixels.pixel(x: left, y: top)
                for y in top..<min(top + block, area.y + area.height) {
                    for x in left..<min(left + block, area.x + area.width) where pixels.pixel(x: x, y: y) != first {
                        Issue.record("pixel \(x),\(y) differs inside its block")
                        return
                    }
                }
            }
        }
        // Outside the masks nothing changed.
        #expect(pixels.pixel(x: 5, y: 600) == original.pixel(x: 5, y: 600))
        #expect(pixels.pixel(x: solidArea.x - 1, y: solidArea.y) == original.pixel(x: solidArea.x - 1, y: solidArea.y))
    }

    /// A pixelated block's colour comes from the whole mask, never from the pixels under that block.
    @Test func pixelateBlocksDoNotDependOnWhatIsUnderThem() throws {
        let fixture = try Fixture.load("window-export-csv")
        let size = PixelSize(width: fixture.image.width, height: fixture.image.height)
        let mask = StillRedactionOCRTests.keyMask
        let area = try #require(StillMarkRenderer.maskPixels(mask.box, in: size))
        let original = try #require(PixelBuffer(fixture.image))
        // The same pixels inside the mask in reverse order: the same average, different text under every block.
        var reversed = original
        let inside = (area.y..<(area.y + area.height)).flatMap { y in
            (area.x..<(area.x + area.width)).map { x in (y * original.width + x) * 4 }
        }
        for (to, from) in zip(inside, inside.reversed()) {
            reversed.bytes.replaceSubrange(to..<(to + 4), with: original.bytes[from..<(from + 4)])
        }
        #expect(reversed != original)
        var first = original
        var second = reversed
        StillMarkRenderer.applyMask(mask, to: &first)
        StillMarkRenderer.applyMask(mask, to: &second)
        #expect(first == second)
    }

    /// Every numbered step shows its number, not only the first one drawn.
    @Test func everyStepShowsItsNumber() throws {
        let image = try solidImage(width: 400, height: 200, color: RGBA(hex: 0x202020))
        let orange = RGBA(hex: 0xFF9500)
        let boxes = [
            NormalizedRect(x: 0.1, y: 0.2, width: 0.1, height: 0.2),
            NormalizedRect(x: 0.6, y: 0.6, width: 0.1, height: 0.2),
        ]
        let steps = try boxes.enumerated().map { index, box -> StillMark in
            StillMark(shape: .step(box, number: try #require(StepNumber(index + 1))), color: orange)
        }
        let burned = try #require(StillMarkRenderer.burn(steps, into: image))
        let pixels = try #require(PixelBuffer(burned.image))
        for box in boxes {
            let area = box.pixels(in: PixelSize(width: 400, height: 200))
            var white = 0
            for y in Int(area.minY)..<Int(area.maxY) {
                for x in Int(area.minX)..<Int(area.maxX) {
                    let pixel = pixels.pixel(x: x, y: y)
                    if pixel.r > 200, pixel.g > 200, pixel.b > 200 { white += 1 }
                }
            }
            #expect(white > 20, "no number drawn in the step at \(box)")
        }
    }

    @Test func noMarksLeaveTheScreenshotAsItIs() throws {
        let fixture = try Fixture.load("window-export-csv")
        let burned = try #require(StillMarkRenderer.burn([], into: fixture.image))
        #expect(burned.image === fixture.image)
    }

    /// A canvas pixel that the mapping says sits over a screenshot pixel shows that pixel's own colour.
    @Test(arguments: ["region-export-csv", "window-export-csv"])
    func canvasPointsShowTheScreenshotPixelsTheyMapTo(fixture name: String) throws {
        let fixture = try Fixture.load(name)
        let still = try #require(
            StillRenderer.render(fixture.image, scale: fixture.scale, style: StillStyle(cornerRadius: 0, shadow: 0)))
        let source = try #require(PixelBuffer(fixture.image))
        let canvas = try #require(PixelBuffer(still.image))
        let content = try #require(StillComposition.contentBounds(of: source)).rect
        var checked = 0
        for row in 1...7 {
            for column in 1...7 {
                let x = content.x + content.width * column / 8
                let y = content.y + content.height * row / 8
                let mapped = still.canvasPoint(forSource: CGPoint(x: x, y: y))
                #expect(
                    canvas.pixel(x: Int(mapped.x), y: Int(mapped.y)).matches(source.pixel(x: x, y: y), tolerance: 2),
                    "\(name) \(x),\(y)")
                checked += 1
            }
        }
        #expect(checked == 49)
        if name == "region-export-csv" {
            #expect(still.cardOrigin != .zero, "the region fixture is balanced, so the mapping goes through the crop")
        }
    }

    /// With balance on, a mark drawn in the card's margin is still in the card.
    @Test func aMarkInTheBalancedMarginStaysVisible() throws {
        let fixture = try Fixture.load("region-export-csv")
        let crop = try #require(StillRenderer.balanceCrop(fixture.image))
        let size = PixelSize(width: fixture.image.width, height: fixture.image.height)
        // A strip in the card's margin on a side where the screenshot has pixels for it.
        let b = crop.bounds
        let strips = [
            CGRect(x: b.x, y: b.y - crop.inset + 1, width: b.width / 3, height: crop.inset - 2),
            CGRect(x: b.x, y: b.y + b.height + 1, width: b.width / 3, height: crop.inset - 2),
            CGRect(x: b.x - crop.inset + 1, y: b.y, width: crop.inset - 2, height: b.height / 3),
            CGRect(x: b.x + b.width + 1, y: b.y, width: crop.inset - 2, height: b.height / 3),
        ]
        let strip = try #require(
            strips.first { CGRect(x: 0, y: 0, width: size.width, height: size.height).contains($0) })
        let box = NormalizedRect(
            x: strip.minX / Double(size.width), y: strip.minY / Double(size.height),
            width: strip.width / Double(size.width), height: strip.height / Double(size.height)
        )
        let mark = StillMark(shape: .highlight(box), color: RGBA(hex: 0x34C759), lineWidth: 0.006)
        let still = try #require(
            StillRenderer.render(
                fixture.image, marks: [mark], scale: fixture.scale, style: StillStyle(cornerRadius: 0, shadow: 0)))
        let plain = try #require(
            StillRenderer.render(fixture.image, scale: fixture.scale, style: StillStyle(cornerRadius: 0, shadow: 0)))
        let centre = still.canvasPoint(forSource: CGPoint(x: box.pixels(in: size).midX, y: box.pixels(in: size).midY))
        let marked = try #require(PixelBuffer(still.image)).pixel(x: Int(centre.x), y: Int(centre.y))
        let unmarked = try #require(PixelBuffer(plain.image)).pixel(x: Int(centre.x), y: Int(centre.y))
        #expect(!marked.matches(unmarked, tolerance: 10), "the highlight in the margin was cropped away")
    }
}
