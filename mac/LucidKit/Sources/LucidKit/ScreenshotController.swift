import AppKit
import Observation
import SwiftUI

/// Runs a screenshot from the menu or the global shortcut: picker, capture, save, still editor.
@MainActor
@Observable
public final class ScreenshotController {
    public let library: CaptureLibrary
    public private(set) var shortcut: Shortcut
    /// Set when macOS refused the shortcut, such as when another app holds it.
    public private(set) var shortcutConflict: Shortcut?
    /// Goes up each time the library window is brought forward, so it rereads what it lists.
    public private(set) var libraryOpenings = 0

    @ObservationIgnored private let store: ShortcutStore
    @ObservationIgnored private let picker = ScreenshotPicker()
    @ObservationIgnored private let capturer = ScreenshotCapturer()
    @ObservationIgnored private var hotKey: GlobalHotKey?
    @ObservationIgnored private var libraryWindow: NSWindow?
    /// Recordings listed in the same library window, beside the screenshots.
    @ObservationIgnored public let recordings: RecordingController?
    @ObservationIgnored private var editorWindow: NSWindow?
    @ObservationIgnored private var recordingEditorWindow: NSWindow?
    @ObservationIgnored private var recordingEditor: RecordingEditorModel?
    @ObservationIgnored private var recordingEditorClose: (any NSObjectProtocol)?
    @ObservationIgnored private let styleStore = StillStyleStore()

    public init(
        library: CaptureLibrary = CaptureLibrary(), store: ShortcutStore = ShortcutStore(),
        recordings: RecordingController? = nil
    ) {
        self.library = library
        self.recordings = recordings
        self.store = store
        shortcut = store.shortcut
    }

    /// Registers the saved shortcut. Call once at launch.
    public func start() {
        guard hotKey == nil else { return }
        hotKey = GlobalHotKey { [weak self] in self?.takeScreenshot() }
        apply(shortcut)
    }

    /// Opens the picker, unless it is already open.
    public func takeScreenshot(mode: CaptureMode = .region) {
        guard !picker.isOpen else { return }
        picker.open(mode: mode) { [weak self] target in
            guard let self, let target else { return }
            Task { await self.capture(target) }
        }
    }

    func capture(_ target: CaptureTarget) async {
        do {
            let shot = try await capturer.capture(target)
            let item = try library.save(shot.image, scale: shot.scale)
            openEditor(for: item)
        } catch let error as CaptureError {
            report(error)
        } catch {
            report(.failed(error.localizedDescription))
        }
    }

    /// Brings the library window forward, creating it the first time.
    public func showLibrary() {
        library.reload()
        libraryOpenings += 1
        let window = libraryWindow ?? makeLibraryWindow()
        libraryWindow = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    /// Opens `item` in the still editor, styled with the last style used, replacing any screenshot open there.
    public func openEditor(for item: LibraryItem) {
        let model = StillEditorModel(
            item: item, library: library, store: styleStore, wallpaper: StillEditorModel.currentWallpaper())
        let window = editorWindow ?? makeEditorWindow()
        editorWindow = window
        window.title = item.name
        window.contentView = NSHostingView(rootView: StillEditorView(model: model))
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    /// Opens a recording to redact areas and export it, replacing any recording open there.
    public func openRecordingEditor(for recording: LibraryRecording) {
        let window = recordingEditorWindow ?? makeEditorWindow(name: "LucidRecordingEditor")
        recordingEditorWindow = window
        window.title = recording.folder.lastPathComponent
        recordingEditor?.pause()
        let model = RecordingEditorModel(recording: recording)
        recordingEditor = model
        // The window is kept when closed, so its player would otherwise play on with nothing on screen.
        recordingEditorClose.map(NotificationCenter.default.removeObserver)
        recordingEditorClose = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { _ in
            MainActor.assumeIsolated { model.pause() }
        }
        window.contentView = NSHostingView(rootView: RecordingEditorView(model: model))
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func makeEditorWindow(name: String = "LucidEditor") -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1100, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier(SceneID.editor)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName(name)
        if !window.setFrameUsingName(name) { window.center() }
        return window
    }

    private func makeLibraryWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 560, height: 420),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "Lucid Library"
        window.identifier = NSUserInterfaceItemIdentifier(SceneID.library)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: LibraryView(screenshots: self, recordings: recordings))
        window.setFrameAutosaveName("LucidLibrary")
        if !window.setFrameUsingName("LucidLibrary") { window.center() }
        return window
    }

    private func report(_ error: CaptureError) {
        let alert = NSAlert()
        alert.messageText = error.errorDescription ?? "The screenshot failed."
        alert.informativeText = error.recoverySuggestion ?? ""
        if error == .screenRecordingDenied {
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate()
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(Permission.screenRecording.settingsURL)
            }
        } else {
            NSApp.activate()
            alert.runModal()
        }
    }

    /// Saves and registers a new shortcut. Returns false, keeping the old one, when macOS refuses it.
    @discardableResult
    public func setShortcut(_ next: Shortcut) -> Bool {
        guard next.isValid else { return false }
        guard apply(next) else {
            apply(shortcut)
            return false
        }
        shortcut = next
        if next == .defaultScreenshot { store.reset() } else { store.save(next) }
        return true
    }

    /// Stops the shortcut from firing while Settings records a new one.
    public func pauseShortcut() { hotKey?.register(nil) }

    public func resumeShortcut() { apply(shortcut) }

    @discardableResult
    private func apply(_ candidate: Shortcut) -> Bool {
        let ok = hotKey?.register(candidate) ?? false
        shortcutConflict = ok ? nil : candidate
        return ok
    }
}
