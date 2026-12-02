import AppKit

/// The Right Option gesture, with the timings of ChatGPT's desktop dictation:
/// hold (100 ms) to dictate while held, double-tap (400 ms) for hands-free, tap to stop.
/// Esc while recording discards the recording. Keys are only watched, never consumed.
@MainActor
final class Hotkey {
    static let keyCode: CGKeyCode = 61          // Right Option
    private static let escape: UInt16 = 53
    private static let deviceMask: UInt = 0x40  // Right Option bit in the device-dependent flags

    var onPrepare: (() -> Void)?
    var onAbandonPreparation: (() -> Void)?
    var onStart: ((_ handsFree: Bool) -> Void)?
    var onStop: ((_ releaseDelay: TimeInterval) -> Void)?
    var onCancel: (() -> Void)?
    var onEscape: (() -> Void)?
    /// Whether a recording is running, and whether it is hands-free.
    var recording: () -> (active: Bool, handsFree: Bool) = { (false, false) }
    /// Seconds a hold-mode release must last before ending the recording.
    var releaseDebounce: () -> TimeInterval = { 0 }

    private var monitor: Any?
    private var isDown = false
    private var startedHandsFree = false    // this press started hands-free, so its release means nothing
    private var pendingStart: DispatchWorkItem?
    private var pendingStop: DispatchWorkItem?
    private var lastTap: Date?

    /// Starts listening. Needs Accessibility permission; without it macOS delivers no key events.
    func install() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
    }

    private func handle(_ event: NSEvent) {
        if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == syntheticEventTag { return }
        if event.type == .flagsChanged, event.keyCode == Self.keyCode {
            let down = event.modifierFlags.rawValue & Self.deviceMask != 0
            if down != isDown {
                isDown = down
                down ? pressed() : released()
            }
        } else if event.type == .keyDown, event.keyCode == Self.escape, recording().active {
            cancelPendingStop()
            onEscape?()
        } else if event.type == .keyDown, isDown {
            otherKey()
        }
    }

    private func cancelPendingStop() {
        pendingStop?.cancel()
        pendingStop = nil
    }

    private func pressed() {
        cancelPendingStop()
        let state = recording()
        if state.active {
            if state.handsFree { onStop?(0) }
            return
        }
        let handsFree = lastTap.map { Date().timeIntervalSince($0) <= 0.4 } ?? false
        lastTap = nil
        if handsFree {
            onPrepare?()
            startedHandsFree = true
            onStart?(true)
            return
        }
        let start = DispatchWorkItem { [weak self] in
            self?.pendingStart = nil
            self?.onStart?(false)
        }
        pendingStart = start
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: start)
        onPrepare?()
    }

    private func released() {
        if startedHandsFree {
            startedHandsFree = false
        } else if let pendingStart {
            pendingStart.cancel()   // released within 100 ms: a tap
            self.pendingStart = nil
            lastTap = Date()
            onAbandonPreparation?()
        } else if recording() == (true, false) {
            let delay = max(0, releaseDebounce())
            if delay == 0 {
                onStop?(0)
            } else {
                cancelPendingStop()
                let stop = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.pendingStop = nil
                    if self.recording() == (true, false) { self.onStop?(delay) }
                }
                pendingStop = stop
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: stop)
            }
        }
    }

    /// Another key while Right Option is down: the user is typing a symbol, not dictating.
    private func otherKey() {
        cancelPendingStop()
        lastTap = nil
        if let pendingStart {
            pendingStart.cancel()
            self.pendingStart = nil
            onAbandonPreparation?()
        } else if recording() == (true, false) {
            onCancel?()
        }
    }
}
