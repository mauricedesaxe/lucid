import AppKit
import CoreMedia

/// Key presses noticed by the typing event tap, as host times only.
final class KeyPressLog: @unchecked Sendable {
    private let lock = NSLock()
    private let clock: @Sendable () -> CMTime
    private var presses: [CMTime] = []
    var tap: CFMachPort?

    init(clock: @escaping @Sendable () -> CMTime = { .hostNow }) {
        self.clock = clock
    }

    /// Called from the tap with the event's type alone.
    func record(_ type: CGEventType) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        case .keyDown:
            let now = clock()
            lock.withLock { presses.append(now) }
        default:
            return
        }
    }

    var all: [CMTime] { lock.withLock { presses } }
}

/// The typing tap's callback. It hands the log the event's type and never reads the event.
let typingTapCallback: CGEventTapCallBack = { _, type, event, info in
    if let info { Unmanaged<KeyPressLog>.fromOpaque(info).takeUnretainedValue().record(type) }
    return Unmanaged.passUnretained(event)
}

/// Watches the pointer and typing while Lucid records.
///
/// Pointer events need no permission. Typing needs Input Monitoring; without it the track says
/// typing was unavailable rather than pretending nobody typed.
@MainActor
final class PointerMonitor {
    private var events = CursorEvents()
    private var monitors: [Any] = []
    private let keys = KeyPressLog()
    private var tapSource: CFRunLoopSource?
    private(set) var typingAvailable = false

    func start() {
        if let location = CGEvent(source: nil)?.location { events.move(to: location, at: .hostNow) }
        let mask: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
        ]
        if let global = NSEvent.addGlobalMonitorForEvents(
            matching: mask,
            handler: { [weak self] event in
                MainActor.assumeIsolated { self?.note(event) }
            })
        {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(
            matching: mask,
            handler: { [weak self] event in
                self?.note(event)
                return event
            })
        {
            monitors.append(local)
        }
        startTypingTap()
    }

    func stop() -> CursorEvents {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        if let tap = keys.tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        tapSource = nil
        var result = events
        for press in keys.all { result.key(.keyDown, at: press) }
        return result
    }

    private func startTypingTap() {
        guard CGPreflightListenEventAccess(),
            let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                eventsOfInterest: CGEventMask(1 << CGEventType.keyDown.rawValue),
                callback: typingTapCallback, userInfo: Unmanaged.passUnretained(keys).toOpaque())
        else { return }
        keys.tap = tap
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        tapSource = source
        typingAvailable = true
    }

    private func note(_ event: NSEvent) {
        guard let location = event.cgEvent?.location else { return }
        let host = CMTime(hostSeconds: event.timestamp)
        switch event.type {
        case .leftMouseDown: events.click(.left, .down, at: location, host: host)
        case .leftMouseUp: events.click(.left, .up, at: location, host: host)
        case .rightMouseDown: events.click(.right, .down, at: location, host: host)
        case .rightMouseUp: events.click(.right, .up, at: location, host: host)
        case .otherMouseDown: events.click(.other, .down, at: location, host: host)
        case .otherMouseUp: events.click(.other, .up, at: location, host: host)
        default: events.move(to: location, at: host)
        }
    }
}
