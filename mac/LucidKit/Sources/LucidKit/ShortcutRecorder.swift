import AppKit
import SwiftUI

/// Shows the screenshot shortcut and records a new one from the next key press.
struct ShortcutRecorder: View {
    let screenshots: ScreenshotController
    @State private var recording = false
    @State private var monitor: Any?
    @State private var message: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack {
                Button(recording ? "Press a shortcut…" : screenshots.shortcut.description) {
                    recording ? stop() : start()
                }
                .accessibilityIdentifier("shortcut-recorder")
                .frame(minWidth: 120)
                if screenshots.shortcut != .defaultScreenshot {
                    Button("Reset") {
                        screenshots.setShortcut(.defaultScreenshot)
                        message = nil
                    }
                    .controlSize(.small)
                }
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(.orange)
            } else if let conflict = screenshots.shortcutConflict {
                Text("\(conflict.description) is taken by another app. Choose another.")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .onDisappear { stop() }
    }

    private func start() {
        recording = true
        message = nil
        screenshots.pauseShortcut()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 {  // Escape cancels.
                stop()
                return nil
            }
            let candidate = Shortcut(event: event)
            if !candidate.isValid {
                message = "Use Command, Control or Option with a key."
            } else if !screenshots.setShortcut(candidate) {
                message = "\(candidate.description) is taken by another app. Choose another."
            } else {
                message = nil
            }
            stop()
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recording { screenshots.resumeShortcut() }
        recording = false
    }
}

extension Shortcut {
    init(event: NSEvent) {
        var modifiers: Modifiers = []
        let flags = event.modifierFlags
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.command) { modifiers.insert(.command) }
        self.init(keyCode: UInt32(event.keyCode), modifiers: modifiers)
    }
}
