import AppKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import LucidKit

/// Compares two renders the way a person would see them: CIE76 colour difference over a mid-grey backdrop plus
/// alpha. A pixel differs when ΔE is above 2.3 (about one just-noticeable difference) or alpha moves by more than
/// 8 of 255. Renders match when at most 1 in 100,000 pixels differ (at least 16) and the mean ΔE stays under 0.5.
struct PerceptualComparison {
    var differing: Int
    var allowed: Int
    var meanDeltaE: Double
    var sameSize: Bool

    var matches: Bool { sameSize && differing <= allowed && meanDeltaE < 0.5 }

    init(_ a: PixelBuffer, _ b: PixelBuffer) {
        sameSize = a.width == b.width && a.height == b.height
        let count = a.width * a.height
        allowed = max(16, count / 100_000)
        guard sameSize else {
            differing = count
            meanDeltaE = .infinity
            return
        }
        var differing = 0
        var total = 0.0
        for index in 0..<count {
            let i = index * 4
            let labA = Self.lab(a.bytes[i], a.bytes[i + 1], a.bytes[i + 2], a.bytes[i + 3])
            let labB = Self.lab(b.bytes[i], b.bytes[i + 1], b.bytes[i + 2], b.bytes[i + 3])
            let deltaE = ((labA.0 - labB.0) * (labA.0 - labB.0) + (labA.1 - labB.1) * (labA.1 - labB.1) + (labA.2 - labB.2) * (labA.2 - labB.2)).squareRoot()
            total += deltaE
            if deltaE > 2.3 || abs(Int(a.bytes[i + 3]) - Int(b.bytes[i + 3])) > 8 { differing += 1 }
        }
        self.differing = differing
        meanDeltaE = total / Double(max(count, 1))
    }

    /// Premultiplied sRGB over 50% grey, to CIE L*a*b* (D65).
    static func lab(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8) -> (Double, Double, Double) {
        let backdrop = 0.5 * (1 - Double(a) / 255)
        func linear(_ c: UInt8) -> Double {
            let v = Double(c) / 255 + backdrop
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        let (lr, lg, lb) = (linear(r), linear(g), linear(b))
        let x = (0.4124 * lr + 0.3576 * lg + 0.1805 * lb) / 0.95047
        let y = 0.2126 * lr + 0.7152 * lg + 0.0722 * lb
        let z = (0.0193 * lr + 0.1192 * lg + 0.9505 * lb) / 1.08883
        func f(_ t: Double) -> Double { t > 0.008856 ? cbrt(t) : 7.787 * t + 16.0 / 116 }
        return (116 * f(y) - 16, 500 * (f(x) - f(y)), 200 * (f(y) - f(z)))
    }
}

struct GoldenCase: CustomTestStringConvertible, Sendable {
    var name: String
    var fixture: String
    var style: StillStyle

    var testDescription: String { name }

    /// Each background on the small region, each canvas preset on the larger region, and the card's shape and
    /// shadow on the window capture, whose transparent corners test the shadow and the transparent background.
    /// Cases about geometry use solid backgrounds, which keep the goldens small.
    static let all: [GoldenCase] =
        StillBackground.presets.map { GoldenCase(name: "background-\($0.key)", fixture: "region-still-grey", style: StillStyle(background: $0)) }
        + AspectPreset.allCases.map { GoldenCase(name: "aspect-\($0.rawValue.replacingOccurrences(of: ":", with: "x"))", fixture: "region-export-csv", style: StillStyle(background: .white, aspect: $0)) }
        + [
            GoldenCase(name: "window-default-card", fixture: "window-export-csv", style: StillStyle(background: .white)),
            GoldenCase(name: "window-square-corners-no-shadow", fixture: "window-export-csv", style: StillStyle(background: .charcoal, cornerRadius: 0, shadow: 0)),
            GoldenCase(name: "window-round-strong-shadow", fixture: "window-export-csv", style: StillStyle(background: .white, cornerRadius: 40, shadow: 1)),
            GoldenCase(name: "window-transparent", fixture: "window-export-csv", style: StillStyle(background: .transparent)),
            GoldenCase(name: "region-unbalanced", fixture: "region-export-csv", style: StillStyle(background: .white, balance: false)),
        ]
}

@Suite struct StillGoldenTests {
    /// Set LUCID_RECORD_GOLDENS=1 to rewrite the goldens after an intended change, then look at every one.
    static let recording = ProcessInfo.processInfo.environment["LUCID_RECORD_GOLDENS"] == "1"
    static let sourceGoldens = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Goldens")

    @Test(arguments: GoldenCase.all)
    func rendersMatchTheirGolden(_ golden: GoldenCase) throws {
        let fixture = try Fixture.load(golden.fixture)
        let still = try #require(StillRenderer.render(fixture.image, scale: fixture.scale, style: golden.style, wallpaper: syntheticWallpaper()))
        if Self.recording {
            try FileManager.default.createDirectory(at: Self.sourceGoldens, withIntermediateDirectories: true)
            try #require(StillRenderer.pngData(still)).write(to: Self.sourceGoldens.appending(path: golden.name + ".png"))
            Issue.record("Recorded \(golden.name).png; unset LUCID_RECORD_GOLDENS and run again.")
            return
        }
        let url = try #require(Bundle.module.url(forResource: golden.name, withExtension: "png", subdirectory: "Goldens"), "no golden \(golden.name).png")
        let expected = try #require(CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        let comparison = PerceptualComparison(try #require(PixelBuffer(still.image)), try #require(PixelBuffer(expected)))
        #expect(comparison.matches, "\(golden.name): \(comparison.differing) pixels differ (allowed \(comparison.allowed)), mean ΔE \(comparison.meanDeltaE), same size \(comparison.sameSize)")
    }

    @Test func theComparisonCatchesASmallChangeAndIgnoresNoise() throws {
        let fixture = try Fixture.load("window-export-csv")
        let base = try #require(StillRenderer.render(fixture.image, scale: fixture.scale, style: .standard))
        let rounder = try #require(StillRenderer.render(fixture.image, scale: fixture.scale, style: StillStyle(cornerRadius: 14)))
        let baseline = try #require(PixelBuffer(base.image))
        #expect(!PerceptualComparison(baseline, try #require(PixelBuffer(rounder.image))).matches)
        // One step of 8-bit rounding on every channel is not a visible change.
        var noisy = baseline
        for index in stride(from: 0, to: noisy.bytes.count, by: 4) where noisy.bytes[index + 3] == 255 {
            noisy.bytes[index] = noisy.bytes[index] == 255 ? 254 : noisy.bytes[index] + 1
        }
        #expect(PerceptualComparison(baseline, noisy).matches)
    }

    @Test func transparentKeepsAlphaAndSocialSizesAreExact() throws {
        let fixture = try Fixture.load("window-export-csv")
        let clear = try #require(StillRenderer.render(fixture.image, scale: fixture.scale, style: StillStyle(background: .transparent, shadow: 0)))
        let pixels = try #require(PixelBuffer(clear.image))
        #expect(pixels.pixel(x: 0, y: 0).a == 0)
        #expect(clear.scale == 2)
        for aspect in AspectPreset.allCases {
            guard let fixed = aspect.fixedSize else { continue }
            let still = try #require(StillRenderer.render(fixture.image, scale: fixture.scale, style: StillStyle(aspect: aspect)))
            #expect(PixelSize(width: still.image.width, height: still.image.height) == fixed)
            #expect(still.scale == 1)
        }
    }
}
