import AppKit
import SwiftUI

/// The full-screen picker: one overlay window per display, a mode bar, and the selection.
@MainActor
public final class ScreenshotPicker {
    private var overlays: [PickerOverlayWindow] = []
    private var state: PickerState?
    private var completion: ((CaptureTarget?) -> Void)?

    public var isOpen: Bool { !overlays.isEmpty }

    public init() {}

    /// Opens the picker. `completion` gets the chosen target, or nil when the person cancelled.
    public func open(mode: CaptureMode = .region, completion: @escaping (CaptureTarget?) -> Void) {
        guard !isOpen else { return }
        let layout = DisplayLayout.current
        let state = PickerState(mode: mode, layout: layout)
        state.finish = { [weak self] target in self?.close(with: target) }
        self.state = state
        self.completion = completion
        state.refreshWindows()

        for screen in NSScreen.screens {
            guard let display = layout.display(id: screen.displayID) else { continue }
            let window = PickerOverlayWindow(screen: screen, display: display, state: state)
            overlays.append(window)
            window.orderFrontRegardless()
        }
        // The overlays are non-activating panels: the person's app stays active, so windows keep their
        // active look in the shot and get focus back on Esc.
        let mouse = NSEvent.mouseLocation
        let startID = layout.display(containing: mouse)?.id
        let start = overlays.first { $0.displayID == startID } ?? overlays.first
        start?.makeKey()
        state.hover(at: mouse)
    }

    public func cancel() { close(with: nil) }

    private func close(with target: CaptureTarget?) {
        for window in overlays { window.orderOut(nil) }
        overlays.removeAll()
        state = nil
        let completion = self.completion
        self.completion = nil
        completion?(target)
    }
}

/// What the picker shows now, shared by every overlay.
@MainActor
@Observable
final class PickerState {
    var mode: CaptureMode
    let layout: DisplayLayout
    /// The drag in AppKit global points, and the display it started on.
    var dragStart: CGPoint?
    var dragCurrent: CGPoint?
    var dragDisplay: CGDirectDisplayID?
    /// The window or display under the pointer.
    var hoveredWindow: WindowCandidate?
    var hoveredDisplay: CGDirectDisplayID?
    var mouse: CGPoint = .zero

    private var windows: [WindowCandidate] = []
    var finish: ((CaptureTarget?) -> Void)?

    init(mode: CaptureMode, layout: DisplayLayout) {
        self.mode = mode
        self.layout = layout
    }

    /// The ordinary windows on screen, front to back, read once per open so the overlays are not among them.
    func refreshWindows() {
        let list =
            CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        windows = list.compactMap(WindowCandidate.init(windowInfo:))
    }

    /// The selection clipped to the display it started on, in AppKit global points.
    var selection: CGRect? {
        guard let dragStart, let dragCurrent, let dragDisplay, let display = layout.display(id: dragDisplay) else {
            return nil
        }
        let rect = CGRect(
            x: min(dragStart.x, dragCurrent.x), y: min(dragStart.y, dragCurrent.y),
            width: abs(dragStart.x - dragCurrent.x), height: abs(dragStart.y - dragCurrent.y)
        ).intersection(display.frame)
        return rect.isNull ? nil : rect
    }

    func hover(at point: CGPoint) {
        mouse = point
        hoveredDisplay = layout.display(containing: point)?.id
        let cgPoint = layout.coreGraphicsPoint(fromAppKit: point)
        hoveredWindow = WindowPicking.window(
            at: cgPoint, in: windows, excluding: ProcessInfo.processInfo.processIdentifier)
    }

    func mouseDown(at point: CGPoint) {
        hover(at: point)
        switch mode {
        case .region:
            dragStart = point
            dragCurrent = point
            dragDisplay = layout.display(containing: point)?.id
        case .window:
            if let hoveredWindow { finish?(.window(hoveredWindow.id)) }
        case .display:
            if let hoveredDisplay { finish?(.display(hoveredDisplay)) }
        }
    }

    func mouseDragged(to point: CGPoint) {
        mouse = point
        guard mode == .region, dragStart != nil else { return }
        dragCurrent = point
    }

    func mouseUp(at point: CGPoint) {
        guard mode == .region, dragStart != nil else { return }
        dragCurrent = point
        defer { dragStart = nil; dragCurrent = nil; dragDisplay = nil }
        guard
            let selection, let dragDisplay,
            selection.width >= 2, selection.height >= 2,
            let region = layout.regionCapture(of: selection, on: dragDisplay)
        else { return }
        finish?(.region(region))
    }

    func switchMode(_ next: CaptureMode) {
        mode = next
        dragStart = nil
        dragCurrent = nil
        dragDisplay = nil
        hover(at: mouse)
    }
}

final class PickerOverlayWindow: NSPanel {
    private let state: PickerState
    let displayID: CGDirectDisplayID

    init(screen: NSScreen, display: DisplayInfo, state: PickerState) {
        self.state = state
        displayID = display.id
        super.init(
            contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        becomesKeyOnlyIfNeeded = false
        isFloatingPanel = true
        hidesOnDeactivate = false
        setFrame(screen.frame, display: false)
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        title = "Lucid Screenshot Picker"
        contentView = PickerContentView(state: state, display: display, size: screen.frame.size)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {  // Escape
            state.finish?(nil)
        } else if let character = event.charactersIgnoringModifiers?.first, let mode = CaptureMode(key: character) {
            state.switchMode(mode)
        } else {
            super.keyDown(with: event)
        }
    }
}

/// Takes the picker's mouse events in AppKit global points, under the drawing and beside the mode bar.
final class PickerContentView: NSView {
    private let state: PickerState

    init(state: PickerState, display: DisplayInfo, size: CGSize) {
        self.state = state
        super.init(frame: CGRect(origin: .zero, size: size))

        let drawing = PassthroughHostingView(rootView: PickerOverlayView(state: state, display: display))
        drawing.frame = bounds
        drawing.autoresizingMask = [.width, .height]
        addSubview(drawing)

        let bar = NSHostingView(rootView: PickerModeBar(state: state))
        let barSize = bar.fittingSize
        bar.frame = CGRect(x: (size.width - barSize.width) / 2, y: 80, width: barSize.width, height: barSize.height)
        bar.autoresizingMask = [.minXMargin, .maxXMargin, .maxYMargin]
        addSubview(bar)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(
            NSTrackingArea(
                rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate], owner: self))
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }
    override func mouseMoved(with event: NSEvent) { state.hover(at: NSEvent.mouseLocation) }
    override func mouseDown(with event: NSEvent) { state.mouseDown(at: NSEvent.mouseLocation) }
    override func mouseDragged(with event: NSEvent) { state.mouseDragged(to: NSEvent.mouseLocation) }
    override func mouseUp(with event: NSEvent) { state.mouseUp(at: NSEvent.mouseLocation) }
}

/// Draws without taking clicks, so they reach the content view below.
final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct PickerOverlayView: View {
    let state: PickerState
    let display: DisplayInfo

    var body: some View {
        ZStack(alignment: .topLeading) {
            dimming
            if state.mode == .region, let selection = localSelection {
                Rectangle()
                    .strokeBorder(Color.white, lineWidth: 1)
                    .frame(width: selection.width, height: selection.height)
                    .offset(x: selection.minX, y: selection.minY)
                if let region = state.selection.flatMap({ state.layout.regionCapture(of: $0, on: display.id) }) {
                    sizeLabel(region.pixelSize.description)
                        .offset(x: selection.minX, y: max(0, selection.minY - 26))
                }
            }
            if state.mode == .window, let frame = localWindowFrame {
                Rectangle()
                    .fill(Color.accentColor.opacity(0.25))
                    .overlay(Rectangle().strokeBorder(Color.accentColor, lineWidth: 2))
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX, y: frame.minY)
            }
        }
        .frame(width: display.frame.width, height: display.frame.height)
        .ignoresSafeArea()
    }

    /// Dims the display, leaving the selection or the hovered display clear.
    private var dimming: some View {
        Canvas { context, size in
            var path = Path(CGRect(origin: .zero, size: size))
            if state.mode == .region, let selection = localSelection {
                path.addRect(selection)
            }
            let tint: Double = state.mode == .display && state.hoveredDisplay == display.id ? 0.08 : 0.3
            context.fill(path, with: .color(.black.opacity(tint)), style: FillStyle(eoFill: true))
        }
        .overlay {
            if state.mode == .display, state.hoveredDisplay == display.id {
                Rectangle().strokeBorder(Color.accentColor, lineWidth: 4)
            }
        }
    }

    /// A rectangle in AppKit global points, in this overlay's top-left coordinates.
    private func local(_ rect: CGRect) -> CGRect {
        CGRect(
            x: rect.minX - display.frame.minX, y: display.frame.maxY - rect.maxY, width: rect.width, height: rect.height
        )
    }

    private var localSelection: CGRect? {
        guard state.dragDisplay == display.id, let selection = state.selection else { return nil }
        return local(selection)
    }

    private var localWindowFrame: CGRect? {
        guard let window = state.hoveredWindow else { return nil }
        let clipped = state.layout.appKitRect(fromCoreGraphics: window.frame).intersection(display.frame)
        return clipped.isNull ? nil : local(clipped)
    }

    private func sizeLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .medium).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 4))
    }
}

/// Region, Window and Display, with the current mode's hint.
struct PickerModeBar: View {
    let state: PickerState

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 4) {
                ForEach(CaptureMode.allCases) { mode in
                    Button {
                        state.switchMode(mode)
                    } label: {
                        Label("\(mode.title)  \(String(mode.key))", systemImage: mode.systemImage)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                state.mode == mode ? Color.accentColor : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                            .foregroundStyle(state.mode == mode ? Color.white : Color.primary)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("picker-mode-\(mode.rawValue)")
                }
            }
            Text(state.mode.hint)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(minWidth: 320)
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .fixedSize()
    }
}

extension NSScreen {
    /// The Core Graphics display ID of this screen.
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}

extension DisplayLayout {
    /// The displays attached now, as AppKit reports them.
    @MainActor public static var current: DisplayLayout {
        DisplayLayout(
            displays: NSScreen.screens.map {
                DisplayInfo(id: $0.displayID, frame: $0.frame, scale: $0.backingScaleFactor)
            })
    }
}
