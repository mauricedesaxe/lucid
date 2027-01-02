import AppKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import LucidKit

/// A real screenshot taken by Lucid on a real Mac, from Fixtures/.
struct Fixture {
    var image: CGImage
    var scale: CGFloat

    static func load(_ name: String) throws -> Fixture {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Fixtures"))
        let (image, scale) = try #require(StillEditorModel.load(url))
        return Fixture(image: image, scale: scale)
    }
}

/// A made-up desktop picture, so the wallpaper background is tested without shipping anyone's wallpaper.
func syntheticWallpaper() throws -> CGImage {
    let width = 640
    let height = 400
    let context = try #require(
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: StillRenderer.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
    let bands: [RGBA] = [
        RGBA(hex: 0x1D3557), RGBA(hex: 0x457B9D), RGBA(hex: 0xA8DADC), RGBA(hex: 0xF1FAEE), RGBA(hex: 0xE63946),
    ]
    for (index, color) in bands.enumerated() {
        context.setFillColor(color.cgColor)
        context.fill(CGRect(x: index * width / bands.count, y: 0, width: width / bands.count + 1, height: height))
    }
    context.setFillColor(RGBA(hex: 0xFFB703).cgColor)
    context.fillEllipse(in: CGRect(x: 380, y: 180, width: 180, height: 180))
    return try #require(context.makeImage())
}

func solidImage(width: Int, height: Int, color: RGBA) throws -> CGImage {
    let context = try #require(
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: StillRenderer.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
    context.setFillColor(color.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(context.makeImage())
}

@Suite struct StillCompositionTests {
    /// Rule: for every screenshot size and every canvas preset, the whole screenshot lies inside the canvas,
    /// centred to within one pixel, at least the padding away from every edge, on a canvas of the preset's size
    /// or ratio. Bounded check: every content size from 1×1 to 48×48 against every preset.
    @Test func everySmallSizeIsCentredInsideACanvasOfThePresetsShape() {
        for aspect in AspectPreset.allCases {
            for width in 1...48 {
                for height in 1...48 {
                    let failure = Self.violation(PixelSize(width: width, height: height), aspect)
                    #expect(failure == nil, "\(aspect.rawValue) \(width)×\(height): \(failure ?? "")")
                    if failure != nil { return }
                }
            }
        }
    }

    /// The same rule at real screenshot sizes, sampled: 2000 sizes per preset up to 6016 px a side, seed 0x5C9.
    @Test func sampledScreenshotSizesKeepTheSameRule() {
        var generator = SeededGenerator(seed: 0x5C9)
        for aspect in AspectPreset.allCases {
            for _ in 0..<2000 {
                let size = PixelSize(
                    width: Int.random(in: 1...6016, using: &generator),
                    height: Int.random(in: 1...6016, using: &generator))
                let failure = Self.violation(size, aspect)
                #expect(failure == nil, "\(aspect.rawValue) \(size): \(failure ?? "")")
                if failure != nil { return }
            }
        }
    }

    /// Why `size` breaks the rule on `aspect`, or nil when it keeps it. The expected answer is worked out from the
    /// rule's own words, not from the layout code.
    static func violation(_ size: PixelSize, _ aspect: AspectPreset) -> String? {
        let layout = StillComposition.layout(content: size, aspect: aspect)
        let canvas = CGSize(width: layout.canvas.width, height: layout.canvas.height)
        let rect = layout.content
        let left = rect.minX
        let right = canvas.width - rect.maxX
        let top = rect.minY
        let bottom = canvas.height - rect.maxY
        let pad = CGFloat(layout.padding)
        let epsilon: CGFloat = 1e-6
        if abs(left - right) > 1 + epsilon || abs(top - bottom) > 1 + epsilon {
            return "not centred: \(left) \(right) \(top) \(bottom)"
        }
        if min(left, right, top, bottom) < pad - epsilon {
            return "closer than the padding \(pad): \(left) \(right) \(top) \(bottom)"
        }
        // The card keeps the screenshot's shape.
        if abs(rect.width * CGFloat(size.height) - rect.height * CGFloat(size.width)) > epsilon * rect.width
            * CGFloat(size.height) + 1e-3
        {
            return "card changed shape: \(rect.size)"
        }
        if let fixed = aspect.fixedSize {
            if layout.canvas != fixed { return "canvas \(layout.canvas) is not \(fixed)" }
            // Fitted: it touches the padding on at least one axis.
            if min(left, right) - pad > 1 + epsilon, min(top, bottom) - pad > 1 + epsilon { return "not fitted" }
        } else {
            if layout.scale != 1 || rect.width != CGFloat(size.width) || rect.height != CGFloat(size.height) {
                return "resampled"
            }
            if rect.minX != rect.minX.rounded() || rect.minY != rect.minY.rounded() {
                return "origin off the pixel grid"
            }
            if let ratio = aspect.ratio {
                // Exact ratio up to the one pixel needed to round the long side.
                let target = CGFloat(ratio.width) / CGFloat(ratio.height)
                if abs(canvas.width - canvas.height * target) > 1, abs(canvas.height - canvas.width / target) > 1 {
                    return "canvas \(layout.canvas) is not \(ratio.width):\(ratio.height)"
                }
            } else if layout.canvas
                != PixelSize(width: size.width + 2 * layout.padding, height: size.height + 2 * layout.padding)
            {
                return "auto canvas adds more than the padding"
            }
        }
        return nil
    }

    @Test func paddingGrowsWithTheContent() {
        #expect(StillComposition.padding(for: PixelSize(width: 10, height: 10)) == 16)
        #expect(StillComposition.padding(for: PixelSize(width: 1000, height: 540)) == 88)
        #expect(StillComposition.padding(for: PixelSize(width: 1800, height: 1176)) == 175)
    }

    /// Rule: trimming removes only rows and columns made entirely of the border colour and keeps every pixel that
    /// differs from it; an image of one colour is not trimmed. Bounded check: every two-colour image up to 4×4.
    @Test func trimmingKeepsEveryContentPixelForEveryTwoColourImageUpToFourByFour() {
        let border = RGBA8(r: 30, g: 30, b: 30, a: 255)
        let ink = RGBA8(r: 200, g: 60, b: 60, a: 255)
        for width in 1...4 {
            for height in 1...4 {
                for pattern in 0..<(1 << (width * height)) {
                    // Bit i set means pixel i is ink; pixel 0 is the border colour by definition of "border".
                    guard pattern & 1 == 0 else { continue }
                    var bytes: [UInt8] = []
                    for index in 0..<(width * height) {
                        let pixel = pattern & (1 << index) != 0 ? ink : border
                        bytes += [pixel.r, pixel.g, pixel.b, pixel.a]
                    }
                    let buffer = PixelBuffer(width: width, height: height, bytes: bytes)
                    let inkPixels = (0..<(width * height)).filter { pattern & (1 << $0) != 0 }.map {
                        ($0 % width, $0 / width)
                    }
                    let result = StillComposition.contentBounds(of: buffer, tolerance: 0)
                    let failure: String?
                    if inkPixels.isEmpty {
                        failure = result == nil ? nil : "a one-colour image was trimmed"
                    } else if let (rect, found) = result {
                        let xs = inkPixels.map(\.0)
                        let ys = inkPixels.map(\.1)
                        let expected = PixelRect(
                            x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()! + 1,
                            height: ys.max()! - ys.min()! + 1)
                        failure =
                            found != border
                            ? "wrong border colour" : (rect == expected ? nil : "got \(rect), expected \(expected)")
                    } else {
                        failure = "content was trimmed away"
                    }
                    #expect(failure == nil, "\(width)×\(height) pattern \(pattern): \(failure ?? "")")
                    if failure != nil { return }
                }
            }
        }
    }

    @Test func balancingARealRegionCentresItsTextWithEvenMargins() throws {
        let fixture = try Fixture.load("region-export-csv")
        let balanced = try #require(StillRenderer.balanced(fixture.image))
        let pixels = try #require(PixelBuffer(balanced))
        let (rect, _) = try #require(StillComposition.contentBounds(of: pixels))
        let right = pixels.width - rect.x - rect.width
        let bottom = pixels.height - rect.y - rect.height
        // The capture has far more background below its last line than above its heading; now every side matches.
        #expect(rect.x == rect.y)
        #expect(right == rect.x)
        #expect(bottom == rect.y)
        #expect(rect.x == StillComposition.inset(for: rect.size))
        #expect(balanced.height < fixture.image.height)
    }

    @Test func aOneColourOrTinyScreenshotStillRenders() throws {
        let blank = try solidImage(width: 300, height: 200, color: RGBA(hex: 0xFFFFFF))
        #expect(StillRenderer.balanced(blank).map { ($0.width, $0.height) } ?? (0, 0) == (300, 200))
        let tiny = try solidImage(width: 1, height: 1, color: RGBA(hex: 0x336699))
        // A 1 px card gets the 16 px minimum padding: 33 px square, then widened to each ratio.
        let expected: [AspectPreset: PixelSize] = [
            .auto: PixelSize(width: 33, height: 33), .square: PixelSize(width: 33, height: 33),
            .wide: PixelSize(width: 59, height: 33), .standard: PixelSize(width: 44, height: 33),
        ]
        for aspect in AspectPreset.allCases {
            let still = try #require(
                StillRenderer.render(tiny, scale: 2, style: StillStyle(aspect: aspect, cornerRadius: 40, shadow: 1)))
            #expect(
                PixelSize(width: still.image.width, height: still.image.height)
                    == (aspect.fixedSize ?? expected[aspect]), "\(aspect.rawValue)")
        }
    }

    @Test func balanceLeavesAScreenshotWithNoEmptyBorderAsItIs() throws {
        // Like a display capture: every edge has content, so there is no border to trim or replace.
        let context = try #require(
            CGContext(
                data: nil, width: 240, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
                space: StillRenderer.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
        // Checks of 10 px, so no edge row or column is one colour.
        for column in 0..<24 {
            for row in 0..<12 {
                let shade = Double((column + row) % 2)
                context.setFillColor(RGBA(red: 0.2 + 0.6 * shade, green: 0.4, blue: 0.8 - 0.6 * shade).cgColor)
                context.fill(CGRect(x: column * 10, y: row * 10, width: 10, height: 10))
            }
        }
        let edgeToEdge = try #require(context.makeImage())
        let balanced = try #require(StillRenderer.balanced(edgeToEdge))
        #expect(balanced.width == 240 && balanced.height == 120)
        #expect(try #require(PixelBuffer(balanced)) == (try #require(PixelBuffer(edgeToEdge))))
    }

    @Test func styleStoreRemembersTheLastStyleAndFallsBackOnBadData() throws {
        let suite = "LucidKitTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = StillStyleStore(defaults: defaults)
        #expect(store.style == .standard)
        let chosen = StillStyle(background: .wallpaper, aspect: .square, balance: false, cornerRadius: 4, shadow: 0)
        store.save(chosen)
        #expect(StillStyleStore(defaults: defaults).style == chosen)
        defaults.set(Data("nope".utf8), forKey: "stillStyle")
        #expect(store.style == .standard)
    }
}
