import CoreGraphics
import Foundation

/// Where the camera recorded beside the screen shows in the studio's output, and when it is hidden.
public struct CameraLayout: Codable, Hashable, Sendable {
    public enum Placement: String, Codable, CaseIterable, Sendable {
        /// Over the screen picture, in a corner.
        case bubble
        /// In a panel of its own beside the screen picture.
        case side

        public var title: String { self == .bubble ? "Bubble" : "Side Panel" }
    }

    public enum Shape: String, Codable, CaseIterable, Sendable {
        case circle
        /// A square with rounded corners.
        case square
        /// A 4:3 rectangle with rounded corners.
        case rectangle

        public var title: String { rawValue.capitalized }
    }

    public enum Corner: String, Codable, CaseIterable, Sendable {
        case topLeft, topRight, bottomLeft, bottomRight

        public var title: String {
            switch self {
            case .topLeft: "Top Left"
            case .topRight: "Top Right"
            case .bottomLeft: "Bottom Left"
            case .bottomRight: "Bottom Right"
            }
        }

        var isLeft: Bool { self == .topLeft || self == .bottomLeft }
        var isTop: Bool { self == .topLeft || self == .topRight }
    }

    /// The sizes a camera may take, as a share of the screen picture's shorter side: the bubble's height, or the
    /// side panel's width.
    public static let sizes = 0.15...0.5

    /// Whether the camera shows at all.
    public var shown: Bool
    public var placement: Placement
    public var shape: Shape
    public var size: Double
    /// The bubble's corner; a side panel takes the corner's side.
    public var corner: Corner
    /// Spans of recording time the camera is hidden in, in order and apart.
    public var hidden: [TimeSpan]

    public init(
        shown: Bool = true, placement: Placement = .bubble, shape: Shape = .circle, size: Double = 0.28,
        corner: Corner = .bottomRight, hidden: [TimeSpan] = []
    ) {
        self.shown = shown
        self.placement = placement
        self.shape = shape
        self.size = size
        self.corner = corner
        self.hidden = hidden
    }

    /// How a recording with a camera shows it until the studio changes it.
    public static let standard = CameraLayout()

    /// True when the camera shows at recording time `time`.
    public func shows(at time: Double) -> Bool {
        shown && !hidden.contains { $0.start <= time && time < $0.end }
    }

    /// This layout with the camera hidden over `span` too.
    public func hiding(_ span: TimeSpan) -> CameraLayout {
        var layout = self
        layout.hidden = StudioEdit.union(hidden + [span])
        return layout
    }

    /// This layout with the camera shown again over `span`, splitting a hidden span it falls inside.
    public func showing(_ span: TimeSpan) -> CameraLayout {
        var layout = self
        layout.hidden = hidden.flatMap { hidden -> [TimeSpan] in
            guard hidden.start < span.end, hidden.end > span.start else { return [hidden] }
            var kept: [TimeSpan] = []
            if hidden.start < span.start { kept.append(TimeSpan(start: hidden.start, end: span.start)) }
            if hidden.end > span.end { kept.append(TimeSpan(start: span.end, end: hidden.end)) }
            return kept
        }
        return layout
    }

    enum CodingKeys: String, CodingKey { case shown, placement, shape, size, corner, hidden }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        shown = try container.decode(Bool.self, forKey: .shown)
        placement = try container.decode(Placement.self, forKey: .placement)
        shape = try container.decode(Shape.self, forKey: .shape)
        size = try container.decode(Double.self, forKey: .size)
        corner = try container.decode(Corner.self, forKey: .corner)
        hidden = try container.decode([TimeSpan].self, forKey: .hidden)
        guard Self.sizes.contains(size) else {
            throw DecodingError.dataCorruptedError(
                forKey: .size, in: container, debugDescription: "a camera's size is from 0.15 to 0.5")
        }
        guard zip(hidden, hidden.dropFirst()).allSatisfy({ $0.end < $1.start }) else {
            throw DecodingError.dataCorruptedError(
                forKey: .hidden, in: container, debugDescription: "hidden spans are out of order or overlap")
        }
    }
}

/// What the screen picture sits on in the output: the still editor's backgrounds, padding, corners, shadow and
/// canvas shape.
public struct FrameStyle: Codable, Hashable, Sendable {
    public var background: StillBackground
    /// Space around the picture, as a share of the geometric mean of the picture's sides.
    public var padding: Double
    /// In points, drawn at two pixels of the recorded picture per point.
    public var cornerRadius: Double
    /// From 0 (none) to 1; its reach follows the padding.
    public var shadow: Double
    public var aspect: AspectPreset

    public static let paddings = 0.0...0.25
    /// The canvas shapes a video may take: its own, or one of the ratio presets.
    public static let aspects: [AspectPreset] = [.auto, .wide, .standard, .square]
    /// The still backgrounds a video may sit on: all but transparent, which an MP4 cannot hold.
    public static let backgrounds = StillBackground.presets.filter { $0 != .transparent }

    public init(
        background: StillBackground = .gradient(.dusk), padding: Double = 0.08, cornerRadius: Double = 12,
        shadow: Double = 0.6, aspect: AspectPreset = .wide
    ) {
        self.background = background
        self.padding = padding
        self.cornerRadius = cornerRadius
        self.shadow = shadow
        self.aspect = aspect
    }

    public static let standard = FrameStyle()

    enum CodingKeys: String, CodingKey { case background, padding, cornerRadius, shadow, aspect }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let key = try container.decode(String.self, forKey: .background)
        guard let background = Self.backgrounds.first(where: { $0.key == key }) else {
            throw DecodingError.dataCorruptedError(
                forKey: .background, in: container, debugDescription: "\(key) is not a video background")
        }
        self.background = background
        padding = try container.decode(Double.self, forKey: .padding)
        cornerRadius = try container.decode(Double.self, forKey: .cornerRadius)
        shadow = try container.decode(Double.self, forKey: .shadow)
        aspect = try container.decode(AspectPreset.self, forKey: .aspect)
        guard Self.paddings.contains(padding), StillStyle.cornerRadiusRange.contains(cornerRadius),
            StillStyle.shadowRange.contains(shadow), Self.aspects.contains(aspect)
        else {
            throw DecodingError.dataCorruptedError(
                forKey: .padding, in: container,
                debugDescription: "padding, corners, shadow or aspect are outside what a video frame takes")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(background.key, forKey: .background)
        try container.encode(padding, forKey: .padding)
        try container.encode(cornerRadius, forKey: .cornerRadius)
        try container.encode(shadow, forKey: .shadow)
        try container.encode(aspect, forKey: .aspect)
    }
}

/// How big the export is and how many frames a second it has.
public struct ExportSettings: Hashable, Sendable {
    public enum Resolution: String, CaseIterable, Sendable {
        /// The canvas at the recorded picture's own pixels.
        case recording
        case hd720, hd1080, qhd1440, uhd4K

        public var title: String {
            switch self {
            case .recording: "Recording"
            case .hd720: "720p"
            case .hd1080: "1080p"
            case .qhd1440: "1440p"
            case .uhd4K: "4K"
            }
        }

        /// The box a landscape canvas is fitted into; nil keeps the recording's pixels.
        var box: PixelSize? {
            switch self {
            case .recording: nil
            case .hd720: PixelSize(width: 1280, height: 720)
            case .hd1080: PixelSize(width: 1920, height: 1080)
            case .qhd1440: PixelSize(width: 2560, height: 1440)
            case .uhd4K: PixelSize(width: 3840, height: 2160)
            }
        }
    }

    public static let frameRates = [30, 60]

    public var resolution: Resolution
    /// Frames a second, every frame on a fixed grid; nil takes the recording's own frame rate, rounded.
    public var frameRate: Int?

    public init(resolution: Resolution = .recording, frameRate: Int? = nil) {
        self.resolution = resolution
        self.frameRate = frameRate
    }

    /// The recording's own size and frame rate.
    public static let recording = ExportSettings()
}

/// Where everything sits on one output frame: the canvas, the screen picture on it and the camera's place. Every
/// rectangle is in output pixels with y down from the top.
public struct StudioCanvas: Equatable, Sendable {
    public let size: PixelSize
    /// Where the screen picture shows.
    public let picture: CGRect
    /// Where the camera shows while it shows; nil without a camera.
    public let camera: CGRect?
    public let cameraShape: CameraLayout.Shape
    /// Output pixels per pixel of the recorded picture.
    public let scale: Double
    /// The picture's corner radius and the shadow's blur and drop, in output pixels.
    public let cornerRadius: Double
    public let shadowBlur: Double
    public let shadowOffset: Double
    public let shadowAlpha: Double
    /// What the canvas shows behind the picture; nil when the picture covers it all.
    public let background: StillBackground?

    /// The canvas for a recorded picture `picture` pixels big framed as `style` says, with a camera laid out as
    /// `camera` says when the recording has one, fitted into `resolution`.
    public init(
        picture: PixelSize, style: FrameStyle?, camera: CameraLayout?, resolution: ExportSettings.Resolution
    ) {
        let width = Double(max(1, picture.width)), height = Double(max(1, picture.height))
        let shorter = min(width, height)
        let padding = (style?.padding ?? 0) * (width * height).squareRoot()
        let side = camera.map { $0.shown && $0.placement == .side } ?? false
        let panel = side ? (camera?.size ?? 0) * shorter : 0
        let gap = side ? max(padding, 0.02 * shorter) : 0
        var canvasWidth = width + panel + gap + 2 * padding
        var canvasHeight = height + 2 * padding
        if let ratio = style?.aspect.ratio {
            let wanted = Double(ratio.width) / Double(ratio.height)
            if canvasWidth / canvasHeight < wanted {
                canvasWidth = canvasHeight * wanted
            } else {
                canvasHeight = canvasWidth / wanted
            }
        }
        var scale = 1.0
        if let box = resolution.box {
            let landscape = canvasWidth >= canvasHeight
            let boxWidth = Double(landscape ? box.width : box.height)
            let boxHeight = Double(landscape ? box.height : box.width)
            scale = min(boxWidth / canvasWidth, boxHeight / canvasHeight)
        }
        // Even sides, as H.264 needs; the content is centred on what rounding leaves.
        let outWidth = max(2, Int((canvasWidth * scale / 2).rounded()) * 2)
        let outHeight = max(2, Int((canvasHeight * scale / 2).rounded()) * 2)
        size = PixelSize(width: outWidth, height: outHeight)
        self.scale = scale
        let contentWidth = (width + panel + gap) * scale
        let left = (Double(outWidth) - contentWidth) / 2
        let top = (Double(outHeight) - height * scale) / 2
        let panelLeft = camera?.corner.isLeft == true
        let pictureX = side && panelLeft ? left + (panel + gap) * scale : left
        self.picture = CGRect(x: pictureX, y: top, width: width * scale, height: height * scale)
        cameraShape = camera?.shape ?? .circle
        if let camera, camera.shown {
            if side {
                let x = panelLeft ? left : pictureX + width * scale + gap * scale
                self.camera = CGRect(x: x, y: top, width: panel * scale, height: height * scale)
            } else {
                let pictureRect = self.picture
                let bubbleHeight = camera.size * min(pictureRect.width, pictureRect.height)
                let bubbleWidth = camera.shape == .rectangle ? bubbleHeight * 4 / 3 : bubbleHeight
                let margin = 0.04 * min(pictureRect.width, pictureRect.height)
                let x = camera.corner.isLeft ? pictureRect.minX + margin : pictureRect.maxX - margin - bubbleWidth
                let y = camera.corner.isTop ? pictureRect.minY + margin : pictureRect.maxY - margin - bubbleHeight
                self.camera = CGRect(x: x, y: y, width: bubbleWidth, height: bubbleHeight)
            }
        } else {
            self.camera = nil
        }
        let style = style.map { style in
            var copy = style
            copy.shadow = min(max(style.shadow, 0), 1)
            return copy
        }
        cornerRadius = min(
            (style?.cornerRadius ?? 0) * 2 * scale, Double(min(picture.width, picture.height)) / 2 * scale)
        shadowBlur = padding * scale * 0.5 * (style?.shadow ?? 0)
        shadowOffset = padding * scale * 0.12 * (style?.shadow ?? 0)
        shadowAlpha = 0.2 + 0.35 * (style?.shadow ?? 0)
        background = style?.background ?? (side ? .charcoal : nil)
    }

    /// The picture's rounded outline in a y-up context the canvas's size.
    var pictureClip: CGPath {
        let flipped = CGRect(
            x: picture.minX, y: Double(size.height) - picture.maxY, width: picture.width, height: picture.height)
        return CGPath(roundedRect: flipped, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
    }

    /// True when the output is the recorded picture alone at its own size.
    public var isPlain: Bool {
        background == nil && camera == nil && picture == CGRect(x: 0, y: 0, width: size.width, height: size.height)
    }
}
