import AppKit
import Foundation
import ScreenCaptureKit
import Testing

@testable import LucidKit

/// The real two-display layout in Fixtures/two-display-layout.json.
struct RecordedLayout: Decodable {
    struct Mode: Decodable {
        var scale: CGFloat
        var pixelWidth: Int
        var pixelHeight: Int
    }

    struct Display: Decodable {
        var id: CGDirectDisplayID
        var name: String
        var frame: [CGFloat]
        var coreGraphicsBounds: [CGFloat]
        var modes: [Mode]

        var frameRect: CGRect { CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3]) }
        var boundsRect: CGRect {
            CGRect(
                x: coreGraphicsBounds[0], y: coreGraphicsBounds[1], width: coreGraphicsBounds[2],
                height: coreGraphicsBounds[3])
        }
    }

    var displays: [Display]

    static func load() throws -> RecordedLayout {
        let url = try #require(
            Bundle.module.url(forResource: "two-display-layout", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(RecordedLayout.self, from: Data(contentsOf: url))
    }

    /// The layout with each display in its mode of the given scale, or its first mode.
    func layout(externalScale: CGFloat) -> DisplayLayout {
        DisplayLayout(
            displays: displays.map { display in
                let mode = display.modes.first { $0.scale == externalScale } ?? display.modes[0]
                return DisplayInfo(id: display.id, frame: display.frameRect, scale: mode.scale)
            })
    }
}

let external: CGDirectDisplayID = 5
let builtIn: CGDirectDisplayID = 1

@Suite struct RegionMathTests {
    @Test func fixtureIsTwoDisplaysWithAMixedScaleMode() throws {
        let recorded = try RecordedLayout.load()
        #expect(recorded.displays.count == 2)
        let mixed = recorded.layout(externalScale: 1)
        #expect(Set(mixed.displays.map(\.scale)) == [1, 2])
    }

    @Test(arguments: [1.0, 2.0])
    func fullDisplaySizesMatchTheRecordedPixels(externalScale: CGFloat) throws {
        let recorded = try RecordedLayout.load()
        let layout = recorded.layout(externalScale: externalScale)
        for display in recorded.displays {
            let mode = display.modes.first { $0.scale == externalScale } ?? display.modes[0]
            #expect(
                layout.display(id: display.id)?.pixelSize == PixelSize(width: mode.pixelWidth, height: mode.pixelHeight)
            )
        }
    }

    @Test func coreGraphicsConversionMatchesTheRecordedBounds() throws {
        let recorded = try RecordedLayout.load()
        let layout = recorded.layout(externalScale: 2)
        for display in recorded.displays {
            #expect(layout.coreGraphicsRect(fromAppKit: display.frameRect) == display.boundsRect)
        }
    }

    @Test func regionOnTheRetinaMainDisplayKeepsEveryPixel() throws {
        let layout = try RecordedLayout.load().layout(externalScale: 2)
        // 400 × 300 points whose bottom-left is 100 points right of and 200 points above the bottom-left.
        let capture = try #require(
            layout.regionCapture(of: CGRect(x: 100, y: 200, width: 400, height: 300), on: external))
        #expect(capture.displayID == external)
        #expect(capture.sourceRect == CGRect(x: 100, y: 1440 - 500, width: 400, height: 300))
        #expect(capture.pixelSize == PixelSize(width: 800, height: 600))
    }

    @Test func sameRegionAtTheExternalDisplaysOneXModeHalvesThePixels() throws {
        let layout = try RecordedLayout.load().layout(externalScale: 1)
        let capture = try #require(
            layout.regionCapture(of: CGRect(x: 100, y: 200, width: 400, height: 300), on: external))
        #expect(capture.sourceRect == CGRect(x: 100, y: 940, width: 400, height: 300))
        #expect(capture.pixelSize == PixelSize(width: 400, height: 300))
    }

    @Test(arguments: [1.0, 2.0])
    func regionOnTheBuiltInDisplayLeftOfMainUsesItsOwnOriginAndScale(externalScale: CGFloat) throws {
        let layout = try RecordedLayout.load().layout(externalScale: externalScale)
        // The built-in display spans x -1728…0 and y 0…1117 in AppKit points; its top is 323 points below main's.
        let capture = try #require(
            layout.regionCapture(of: CGRect(x: -1700, y: 17, width: 600, height: 100), on: builtIn))
        #expect(capture.displayID == builtIn)
        #expect(capture.sourceRect == CGRect(x: 28, y: 1117 - 117, width: 600, height: 100))
        #expect(capture.pixelSize == PixelSize(width: 1200, height: 200))
    }

    @Test(arguments: [1.0, 2.0])
    func aDragAcrossTheDisplayEdgeIsClippedToTheDisplayItStartedOn(externalScale: CGFloat) throws {
        let layout = try RecordedLayout.load().layout(externalScale: externalScale)
        let across = CGRect(x: -200, y: 1000, width: 500, height: 300)  // built-in x -200…0, main x 0…300
        let onMain = try #require(layout.regionCapture(of: across, on: external))
        #expect(onMain.sourceRect == CGRect(x: 0, y: 1440 - 1300, width: 300, height: 300))
        #expect(onMain.pixelSize == PixelSize(width: Int(300 * externalScale), height: Int(300 * externalScale)))

        let onBuiltIn = try #require(layout.regionCapture(of: across, on: builtIn))
        // Clipped to the built-in display's top edge at y 1117.
        #expect(onBuiltIn.sourceRect == CGRect(x: 1528, y: 0, width: 200, height: 117))
        #expect(onBuiltIn.pixelSize == PixelSize(width: 400, height: 234))
    }

    @Test func fractionalSelectionsWidenToWholePixels() throws {
        let layout = try RecordedLayout.load().layout(externalScale: 1)
        // 0.25 point is half a pixel on the 2x built-in display and a quarter pixel on the 1x main display.
        let retina = try #require(
            layout.regionCapture(of: CGRect(x: -1000.25, y: 500.25, width: 10.5, height: 10.5), on: builtIn))
        #expect(retina.pixelSize == PixelSize(width: 22, height: 22))
        #expect(retina.sourceRect == CGRect(x: 727.5, y: 606, width: 11, height: 11))

        let standard = try #require(
            layout.regionCapture(of: CGRect(x: 10.25, y: 10.25, width: 10.5, height: 10.5), on: external))
        #expect(standard.pixelSize == PixelSize(width: 11, height: 11))
        #expect(standard.sourceRect == CGRect(x: 10, y: 1419, width: 11, height: 11))
    }

    @Test func selectionsOffTheDisplayOrNarrowerThanAPixelGiveNothing() throws {
        let layout = try RecordedLayout.load().layout(externalScale: 2)
        #expect(layout.regionCapture(of: CGRect(x: 100, y: 100, width: 50, height: 50), on: builtIn) == nil)
        #expect(layout.regionCapture(of: CGRect(x: 100, y: 100, width: 0, height: 50), on: external) == nil)
        #expect(layout.regionCapture(of: CGRect(x: 100, y: 100, width: 50, height: 50), on: 99) == nil)
    }

    @Test func pointsFindTheirDisplay() throws {
        let layout = try RecordedLayout.load().layout(externalScale: 1)
        #expect(layout.display(containing: CGPoint(x: -1, y: 10))?.id == builtIn)
        #expect(layout.display(containing: CGPoint(x: 0, y: 10))?.id == external)
        #expect(layout.display(containing: CGPoint(x: -10, y: 1300)) == nil)
        // NSEvent.mouseLocation reports y == maxY on a display's top pixel row.
        #expect(layout.display(containing: CGPoint(x: 10, y: 1440))?.id == external)
        #expect(layout.display(containing: CGPoint(x: -10, y: 1117))?.id == builtIn)
        #expect(layout.display(containing: CGPoint(x: 10, y: 0)) == nil)
    }

    @Test func appKitAndCoreGraphicsRectsConvertBothWays() throws {
        let recorded = try RecordedLayout.load()
        let layout = recorded.layout(externalScale: 2)
        for display in recorded.displays {
            #expect(layout.appKitRect(fromCoreGraphics: display.boundsRect) == display.frameRect)
        }
    }

    /// Every region inside a display maps inside that display's pixels and covers the selection.
    @Test(arguments: [1.0, 2.0])
    func everyRegionStaysInsideItsDisplayAndCoversTheSelection(externalScale: CGFloat) throws {
        let recorded = try RecordedLayout.load()
        let layout = recorded.layout(externalScale: externalScale)
        let mainHeight = try #require(recorded.displays.first { $0.frameRect.origin == .zero }).frameRect.height
        var generator = SeededGenerator(seed: 0x4C55_4349)
        for recordedDisplay in recorded.displays {
            let display = try #require(layout.display(id: recordedDisplay.id))
            // Regions are generated in Core Graphics global points around the display's recorded bounds, and
            // the expected display-local area comes from those bounds, not from the code under test.
            let bounds = recordedDisplay.boundsRect
            for _ in 0..<500 {
                let cgSelection = CGRect(
                    x: bounds.minX + CGFloat(Double.random(in: -200...bounds.width, using: &generator)),
                    y: bounds.minY + CGFloat(Double.random(in: -200...bounds.height, using: &generator)),
                    width: CGFloat(Double.random(in: 0...900, using: &generator)),
                    height: CGFloat(Double.random(in: 0...900, using: &generator))
                )
                let selection = CGRect(
                    x: cgSelection.minX, y: mainHeight - cgSelection.maxY, width: cgSelection.width,
                    height: cgSelection.height)
                guard let capture = layout.regionCapture(of: selection, on: display.id) else { continue }
                #expect(CGRect(origin: .zero, size: bounds.size).contains(capture.sourceRect))
                let local = cgSelection.intersection(bounds).offsetBy(dx: -bounds.minX, dy: -bounds.minY)
                #expect(capture.sourceRect.insetBy(dx: -1e-9, dy: -1e-9).contains(local))
                #expect(CGFloat(capture.pixelSize.width) == capture.sourceRect.width * display.scale)
                #expect(CGFloat(capture.pixelSize.height) == capture.sourceRect.height * display.scale)
            }
        }
    }
}

/// SplitMix64, so the generated regions are the same on every run.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite struct WindowPickingTests {
    let windows = [
        WindowCandidate(
            id: 10, frame: CGRect(x: 0, y: 0, width: 2560, height: 24), ownerPID: 50, layer: 24, ownerName: "Menu"),
        WindowCandidate(
            id: 11, frame: CGRect(x: 0, y: 0, width: 2560, height: 1440), ownerPID: 42, layer: 0, ownerName: "Lucid"),
        WindowCandidate(
            id: 12, frame: CGRect(x: 100, y: 100, width: 400, height: 300), ownerPID: 60, layer: 0, alpha: 0,
            ownerName: "Hidden"),
        WindowCandidate(
            id: 13, frame: CGRect(x: 100, y: 100, width: 800, height: 600), ownerPID: 70, layer: 0, ownerName: "Safari"),
        WindowCandidate(
            id: 14, frame: CGRect(x: 0, y: 0, width: 2560, height: 1440), ownerPID: 80, layer: 0, ownerName: "Finder"),
    ]

    @Test func picksTheFrontmostOrdinaryWindowSkippingLucidMenusAndHiddenWindows() {
        #expect(WindowPicking.window(at: CGPoint(x: 200, y: 10), in: windows, excluding: 42)?.id == 14)
        #expect(WindowPicking.window(at: CGPoint(x: 200, y: 200), in: windows, excluding: 42)?.id == 13)
        #expect(WindowPicking.window(at: CGPoint(x: 1000, y: 1000), in: windows, excluding: 42)?.id == 14)
        #expect(WindowPicking.window(at: CGPoint(x: 5000, y: 5000), in: windows, excluding: 42) == nil)
    }

    @Test func readsAWindowListEntry() {
        let info: [String: Any] = [
            kCGWindowNumber as String: 77,
            kCGWindowOwnerPID as String: 123,
            kCGWindowLayer as String: 0,
            kCGWindowAlpha as String: 1.0,
            kCGWindowOwnerName as String: "Notes",
            kCGWindowBounds as String: CGRect(x: -1728, y: 323, width: 800, height: 600).dictionaryRepresentation,
        ]
        let window = WindowCandidate(windowInfo: info)
        #expect(
            window
                == WindowCandidate(
                    id: 77, frame: CGRect(x: -1728, y: 323, width: 800, height: 600), ownerPID: 123, layer: 0,
                    ownerName: "Notes"))
        #expect(WindowCandidate(windowInfo: [:]) == nil)
    }
}

@Suite struct ShortcutTests {
    @Test func defaultIsCommandShiftSix() {
        #expect(Shortcut.defaultScreenshot.description == "⇧⌘6")
        #expect(Shortcut.defaultScreenshot.carbonModifiers == UInt32(0x0100 | 0x0200))  // cmdKey | shiftKey
        #expect(Shortcut.defaultScreenshot.isValid)
    }

    @Test func needsCommandControlOrOption() {
        #expect(!Shortcut(keyCode: 22, modifiers: []).isValid)
        #expect(!Shortcut(keyCode: 22, modifiers: [.shift]).isValid)
        #expect(Shortcut(keyCode: 22, modifiers: [.control, .option]).isValid)
        #expect(!Shortcut(keyCode: 0xFFFF, modifiers: [.command]).isValid)
    }

    @Test func describesModifiersInMenuOrder() {
        #expect(Shortcut(keyCode: 26, modifiers: [.command, .shift, .option, .control]).description == "⌃⌥⇧⌘7")
        #expect(Shortcut(keyCode: 122, modifiers: [.option]).description == "⌥F1")
    }

    @MainActor
    @Test func storeKeepsTheChosenShortcutAndFallsBackOnBadData() throws {
        let suite = "LucidKitTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ShortcutStore(defaults: defaults)
        #expect(store.shortcut == .defaultScreenshot)

        let seven = Shortcut(keyCode: 26, modifiers: [.command, .shift])
        store.save(seven)
        #expect(ShortcutStore(defaults: defaults).shortcut == seven)

        defaults.set(Data("not json".utf8), forKey: ShortcutStore.key)
        #expect(store.shortcut == .defaultScreenshot)
        store.save(Shortcut(keyCode: 26, modifiers: [.shift]))
        #expect(store.shortcut == .defaultScreenshot)
    }
}

@MainActor
@Suite struct CaptureLibraryTests {
    func makeLibrary() throws -> (CaptureLibrary, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LucidKitTests-\(UUID().uuidString)")
        return (CaptureLibrary(folder: folder), folder)
    }

    func image(width: Int, height: Int) throws -> CGImage {
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    @Test func savesAFullResolutionPNGThatRemembersItsRetinaScale() throws {
        let (library, folder) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = try library.save(
            image(width: 800, height: 600), scale: 2, at: Date(timeIntervalSince1970: 1_798_815_903))

        #expect(item.pixelSize == PixelSize(width: 800, height: 600))
        #expect(library.items.map(\.name) == [item.name])
        let source = try #require(CGImageSourceCreateWithURL(item.url as CFURL, nil))
        #expect(CGImageSourceGetType(source) as String? == "public.png")
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(properties[kCGImagePropertyDPIWidth] as? Int == 144)
        #expect(NSImage(contentsOf: item.url)?.size == CGSize(width: 400, height: 300))
    }

    @Test func namesShotsByTimeAndNumbersShotsInTheSameSecond() throws {
        let (library, folder) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: folder) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let date = try #require(
            calendar.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 17, minute: 5, second: 3)))
        let first = try library.save(image(width: 4, height: 4), scale: 1, at: date)
        let second = try library.save(image(width: 4, height: 4), scale: 1, at: date)
        #expect(first.url.lastPathComponent == "Lucid 2027-01-01 at 17.05.03.png")
        #expect(second.url.lastPathComponent == "Lucid 2027-01-01 at 17.05.03 2.png")
        #expect(library.items.count == 2)
    }

    @Test func deleteMovesTheFileToTheTrashAndDropsTheRow() throws {
        let (library, folder) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = try library.save(image(width: 4, height: 4), scale: 1)
        let trashed = try #require(try library.delete(item))
        // Leave nothing in the account's real Trash.
        defer { try? FileManager.default.removeItem(at: trashed) }
        #expect(library.items.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: item.url.path))
        #expect(FileManager.default.fileExists(atPath: trashed.path))
        #expect(trashed.pathComponents.contains(".Trash"))
    }

    @Test func copyPutsThePNGBytesAndTheFileOnThePasteboard() throws {
        let (library, folder) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = try library.save(image(width: 4, height: 4), scale: 2)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("LucidKitTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        try library.copy(item, to: pasteboard)
        #expect(pasteboard.data(forType: .png) == (try Data(contentsOf: item.url)))
        #expect(pasteboard.string(forType: .fileURL) == item.url.absoluteString)
    }
}

@Suite struct CaptureErrorTests {
    @Test func screenRecordingRefusalPointsToSystemSettings() {
        let refused = NSError(domain: SCStreamErrorDomain, code: SCStreamError.userDeclined.rawValue)
        let error = CaptureError(refused)
        #expect(error == .screenRecordingDenied)
        #expect(error.recoverySuggestion?.contains("System Settings") == true)
        #expect(
            CaptureError(NSError(domain: "other", code: 1))
                == .failed(NSError(domain: "other", code: 1).localizedDescription))
    }
}
