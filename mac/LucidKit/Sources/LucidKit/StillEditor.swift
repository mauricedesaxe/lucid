import AppKit
import ImageIO
import Observation
import SwiftUI

/// One screenshot open in the still editor: its style, the latest render, and export and copy.
@MainActor
@Observable
public final class StillEditorModel {
    public let item: LibraryItem
    public var style: StillStyle {
        didSet {
            guard style != oldValue else { return }
            store.save(style)
            scheduleRender()
        }
    }

    public private(set) var rendered: StyledStill?
    public private(set) var failure: String?
    /// What the last export or copy did, shown under the buttons.
    public private(set) var status: String?

    @ObservationIgnored private let library: CaptureLibrary
    @ObservationIgnored private let store: StillStyleStore
    @ObservationIgnored private let source: CGImage?
    @ObservationIgnored private let scale: CGFloat
    @ObservationIgnored private let wallpaper: CGImage?
    /// The style `rendered` shows.
    @ObservationIgnored private var renderedStyle: StillStyle?
    /// The screenshot after balancing, which no other control changes, made once.
    @ObservationIgnored private var balancedCard: CGImage?
    @ObservationIgnored private var rendering = false
    /// The newest style waiting for the render in flight to finish.
    @ObservationIgnored private var pending: StillStyle?

    public init(item: LibraryItem, library: CaptureLibrary, store: StillStyleStore = StillStyleStore(), wallpaper: CGImage? = nil) {
        self.item = item
        self.library = library
        self.store = store
        self.wallpaper = wallpaper
        style = store.style
        if let (image, scale) = Self.load(item.url) {
            source = image
            self.scale = scale
        } else {
            source = nil
            scale = 1
            failure = "Lucid could not open \(item.url.lastPathComponent). It may have been moved or deleted."
        }
        scheduleRender()
    }

    /// False when the screenshot could not be read, so the editor shows that instead of waiting for a render.
    public var canRender: Bool { source != nil }

    /// Whether the wallpaper background has a wallpaper to blur, or falls back to a gradient.
    public var hasWallpaper: Bool { wallpaper != nil }

    /// Renders off the main thread, one render at a time: changes made meanwhile collapse into the newest style,
    /// which renders next, so dragging a slider never queues a render per step.
    private func scheduleRender() {
        guard source != nil else { return }
        pending = style
        if !rendering { startNextRender() }
    }

    private func startNextRender() {
        guard let next = pending, let source else { return }
        pending = nil
        rendering = true
        let cached = next.balance ? balancedCard : source
        let scale = scale
        let wallpaper = wallpaper
        Task.detached(priority: .userInitiated) { [weak self] in
            let card = cached ?? StillRenderer.balanced(source)
            let still = card.flatMap { StillRenderer.render(card: $0, scale: scale, style: next, wallpaper: wallpaper) }
            await self?.finish(still, style: next, balanced: next.balance ? card : nil)
        }
    }

    private func finish(_ still: StyledStill?, style finished: StillStyle, balanced card: CGImage?) {
        rendering = false
        if let card { balancedCard = card }
        rendered = still
        renderedStyle = finished
        if still == nil { failure = "Lucid could not style this screenshot." }
        startNextRender()
    }

    /// The render of the current style: the preview when it is up to date, otherwise a fresh one.
    public func currentRender() async -> StyledStill? {
        if let rendered, renderedStyle == style { return rendered }
        guard let source else { return nil }
        let style = style
        let cached = style.balance ? balancedCard : source
        let scale = scale
        let wallpaper = wallpaper
        return await Task.detached(priority: .userInitiated) {
            (cached ?? StillRenderer.balanced(source)).flatMap { StillRenderer.render(card: $0, scale: scale, style: style, wallpaper: wallpaper) }
        }.value
    }

    /// Saves the styled PNG into the library beside the original, which stays as it was.
    @discardableResult
    public func export() async -> LibraryItem? {
        guard let still = await currentRender() else { return nil }
        do {
            let saved = try library.saveStyled(still, from: item)
            status = "Saved \(saved.url.lastPathComponent)"
            return saved
        } catch {
            failure = error.localizedDescription
            return nil
        }
    }

    /// Puts the styled PNG on the pasteboard.
    public func copy(to pasteboard: NSPasteboard = .general) async {
        guard let still = await currentRender(), let data = StillRenderer.pngData(still) else {
            failure = "Lucid could not copy this screenshot."
            return
        }
        library.copy(png: data, to: pasteboard)
        status = "Copied \(still.layout.canvas.description) px PNG"
    }

    public func dismissFailure() { failure = nil }

    /// The image and its pixels per point, from the PNG's recorded resolution.
    nonisolated static func load(_ url: URL) -> (CGImage, CGFloat)? {
        guard
            let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let dpi = (properties?[kCGImagePropertyDPIWidth] as? Double) ?? 72
        return (image, max(1, (dpi / 72).rounded()))
    }

    /// The main display's desktop picture, decoded at most 2048 px wide, or nil when macOS gives none.
    public static func currentWallpaper() -> CGImage? {
        guard
            let screen = NSScreen.main,
            let url = NSWorkspace.shared.desktopImageURL(for: screen),
            let source = CGImageSourceCreateWithURL(url as CFURL, nil)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// The still editor window: the styled preview, and the controls beside it.
public struct StillEditorView: View {
    @Bindable var model: StillEditorModel

    public init(model: StillEditorModel) {
        self.model = model
    }

    public var body: some View {
        HStack(spacing: 0) {
            preview
                .frame(minWidth: 480, maxWidth: .infinity, minHeight: 360, maxHeight: .infinity)
                .padding(20)
            Divider()
            controls
                .frame(width: 280)
        }
        .frame(minWidth: 800, minHeight: 480)
        .alert("Lucid", isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.dismissFailure() } })) {
            Button("OK") { model.dismissFailure() }
        } message: {
            Text(model.failure ?? "")
        }
    }

    private var preview: some View {
        ZStack {
            if let still = model.rendered {
                Image(decorative: still.image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .background {
                        if model.style.background == .transparent { Checkerboard() }
                    }
                    .accessibilityElement()
                    .accessibilityLabel("Styled preview, \(still.layout.canvas.description) pixels")
                    .accessibilityIdentifier("editor-preview")
            } else if model.canRender {
                ProgressView()
            } else {
                ContentUnavailableView("Cannot Open Screenshot", systemImage: "photo.badge.exclamationmark", description: Text(model.item.url.lastPathComponent))
            }
        }
    }

    private var controls: some View {
        Form {
            Section("Background") {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(44), spacing: 8), count: 5), spacing: 8) {
                    ForEach(StillBackground.presets, id: \.self) { background in
                        BackgroundSwatch(background: background, selected: model.style.background == background) {
                            model.style.background = background
                        }
                    }
                }
                .padding(.vertical, 4)
                if model.style.background == .wallpaper, !model.hasWallpaper {
                    Text("No desktop picture to blur; using a gradient.").font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Canvas") {
                Picker("Size", selection: $model.style.aspect) {
                    ForEach(AspectPreset.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("aspect-picker")
                Toggle("Balance composition", isOn: $model.style.balance)
                    .help("Trims empty borders and centres the content with even margins.")
                    .accessibilityIdentifier("balance-toggle")
            }
            Section("Card") {
                LabeledContent("Corners") {
                    Slider(value: $model.style.cornerRadius, in: StillStyle.cornerRadiusRange)
                        .accessibilityIdentifier("corner-radius")
                }
                LabeledContent("Shadow") {
                    Slider(value: $model.style.shadow, in: StillStyle.shadowRange)
                        .accessibilityIdentifier("shadow")
                }
            }
            Section {
                if let still = model.rendered {
                    LabeledContent("Output", value: "\(still.layout.canvas.description) px")
                        .accessibilityIdentifier("output-size")
                }
                HStack {
                    Button("Copy") { Task { await model.copy() } }
                        .keyboardShortcut("c", modifiers: .command)
                        .accessibilityIdentifier("editor-copy")
                    Spacer()
                    Button("Export PNG") { Task { await model.export() } }
                        .keyboardShortcut("s", modifiers: .command)
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("editor-export")
                }
                .disabled(model.rendered == nil)
                if let status = model.status {
                    Text(status).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("editor-status")
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct BackgroundSwatch: View {
    let background: StillBackground
    let selected: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            ZStack {
                switch background {
                case .gradient(let preset):
                    LinearGradient(colors: [Color(cgColor: preset.colors.start.cgColor), Color(cgColor: preset.colors.end.cgColor)], startPoint: .topLeading, endPoint: .bottomTrailing)
                case .solid(let color):
                    Color(cgColor: color.cgColor)
                case .wallpaper:
                    Color.gray.opacity(0.3).overlay(Image(systemName: "photo").foregroundStyle(.secondary))
                case .transparent:
                    Checkerboard()
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: selected ? 3 : 1))
        }
        .buttonStyle(.plain)
        // The selection outline marks the chosen background; a focus ring on the last one clicked would look like a second choice.
        .focusEffectDisabled()
        .help(background.title)
        .accessibilityLabel(background.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("background-\(background.key)")
    }
}

/// The usual grey squares that show where an image is transparent.
struct Checkerboard: View {
    var body: some View {
        Canvas { context, size in
            let square: CGFloat = 8
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(white: 0.92))
            for row in 0..<Int((size.height / square).rounded(.up)) {
                for column in 0..<Int((size.width / square).rounded(.up)) where (row + column).isMultiple(of: 2) {
                    context.fill(Path(CGRect(x: CGFloat(column) * square, y: CGFloat(row) * square, width: square, height: square)), with: .color(white: 0.78))
                }
            }
        }
    }
}
