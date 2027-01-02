import CoreGraphics
import Foundation

/// An sRGB colour with components from 0 to 1.
public struct RGBA: Codable, Hashable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    /// 0xRRGGBB.
    public init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }

    public var cgColor: CGColor {
        CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [red, green, blue, alpha])!
    }
}

/// The two-colour gradients offered as backgrounds, drawn from the top-left corner to the bottom-right.
public enum GradientPreset: String, CaseIterable, Codable, Sendable {
    case dusk
    case ocean
    case sunset
    case mint
    case candy
    case graphite

    public var title: String { rawValue.capitalized }

    public var colors: (start: RGBA, end: RGBA) {
        switch self {
        case .dusk: (RGBA(hex: 0x6A5ACD), RGBA(hex: 0xE0729A))
        case .ocean: (RGBA(hex: 0x2193B0), RGBA(hex: 0x6DD5ED))
        case .sunset: (RGBA(hex: 0xFF7E5F), RGBA(hex: 0xFEB47B))
        case .mint: (RGBA(hex: 0x43C6AC), RGBA(hex: 0xF8FFAE))
        case .candy: (RGBA(hex: 0xA18CD1), RGBA(hex: 0xFBC2EB))
        case .graphite: (RGBA(hex: 0x3A3F47), RGBA(hex: 0x16181C))
        }
    }
}

/// What the styled screenshot sits on.
public enum StillBackground: Hashable, Codable, Sendable {
    case gradient(GradientPreset)
    case solid(RGBA)
    /// The desktop wallpaper, blurred.
    case wallpaper
    case transparent

    public static let white = StillBackground.solid(RGBA(hex: 0xF5F5F7))
    public static let charcoal = StillBackground.solid(RGBA(hex: 0x1C1C1E))

    /// Every background the editor offers, in the order it shows them.
    public static let presets: [StillBackground] =
        GradientPreset.allCases.map(StillBackground.gradient) + [.white, .charcoal, .wallpaper, .transparent]

    public var title: String {
        switch self {
        case .gradient(let preset): preset.title
        case .solid(let color) where color == Self.white.solidColor: "White"
        case .solid(let color) where color == Self.charcoal.solidColor: "Charcoal"
        case .solid: "Solid"
        case .wallpaper: "Wallpaper"
        case .transparent: "Transparent"
        }
    }

    /// A stable name for file names and accessibility identifiers.
    public var key: String {
        switch self {
        case .gradient(let preset): "gradient-\(preset.rawValue)"
        case .solid: "solid-\(title.lowercased())"
        case .wallpaper: "wallpaper"
        case .transparent: "transparent"
        }
    }

    var solidColor: RGBA? {
        if case .solid(let color) = self { color } else { nil }
    }
}

/// The canvas shape: a ratio that keeps the screenshot's own pixels, or a fixed social size it is fitted into.
public enum AspectPreset: String, CaseIterable, Codable, Sendable {
    /// The screenshot's own shape plus padding.
    case auto
    case wide = "16:9"
    case standard = "4:3"
    case square = "1:1"
    case xPost = "x-post"
    case instagramPortrait = "instagram-portrait"
    case instagramStory = "instagram-story"
    case linkedIn = "linkedin"
    case openGraph = "open-graph"

    public var title: String {
        switch self {
        case .auto: "Auto"
        case .wide: "16:9"
        case .standard: "4:3"
        case .square: "1:1"
        case .xPost: "X post · 1600×900"
        case .instagramPortrait: "Instagram portrait · 1080×1350"
        case .instagramStory: "Story · 1080×1920"
        case .linkedIn: "LinkedIn · 1200×627"
        case .openGraph: "Link preview · 1200×630"
        }
    }

    /// Width over height, or nil for auto.
    public var ratio: (width: Int, height: Int)? {
        switch self {
        case .auto: nil
        case .wide: (16, 9)
        case .standard: (4, 3)
        case .square: (1, 1)
        default: fixedSize.map { ($0.width, $0.height) }
        }
    }

    /// The exact output size of a social preset; nil for the ratio presets, which keep the screenshot's pixels.
    public var fixedSize: PixelSize? {
        switch self {
        case .auto, .wide, .standard, .square: nil
        case .xPost: PixelSize(width: 1600, height: 900)
        case .instagramPortrait: PixelSize(width: 1080, height: 1350)
        case .instagramStory: PixelSize(width: 1080, height: 1920)
        case .linkedIn: PixelSize(width: 1200, height: 627)
        case .openGraph: PixelSize(width: 1200, height: 630)
        }
    }
}

/// Everything the still editor can change. The default makes a screenshot presentable with no further choice.
public struct StillStyle: Codable, Hashable, Sendable {
    public var background: StillBackground
    public var aspect: AspectPreset
    /// Trims empty borders and gives the content even margins of its own background colour.
    public var balance: Bool
    /// In points; scaled by the screenshot's pixel density and capped at half the content's short side.
    public var cornerRadius: Double
    /// From 0 (none) to 1; its size follows the padding, so it never runs off the canvas.
    public var shadow: Double

    public static let cornerRadiusRange: ClosedRange<Double> = 0...40
    public static let shadowRange: ClosedRange<Double> = 0...1

    public init(
        background: StillBackground = .gradient(.dusk),
        aspect: AspectPreset = .auto,
        balance: Bool = true,
        cornerRadius: Double = 12,
        shadow: Double = 0.6
    ) {
        self.background = background
        self.aspect = aspect
        self.balance = balance
        self.cornerRadius = cornerRadius
        self.shadow = shadow
    }

    public static let standard = StillStyle()

    /// The same style with its numbers inside their ranges.
    public var clamped: StillStyle {
        var copy = self
        copy.cornerRadius = min(max(cornerRadius, Self.cornerRadiusRange.lowerBound), Self.cornerRadiusRange.upperBound)
        copy.shadow = min(max(shadow, Self.shadowRange.lowerBound), Self.shadowRange.upperBound)
        return copy
    }
}

/// Remembers the last style used, so the next screenshot opens the way the person left the editor.
public struct StillStyleStore: Sendable {
    nonisolated(unsafe) private let defaults: UserDefaults
    private let key = "stillStyle"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var style: StillStyle {
        guard let data = defaults.data(forKey: key), let style = try? JSONDecoder().decode(StillStyle.self, from: data)
        else {
            return .standard
        }
        return style.clamped
    }

    public func save(_ style: StillStyle) {
        if let data = try? JSONEncoder().encode(style) { defaults.set(data, forKey: key) }
    }
}
