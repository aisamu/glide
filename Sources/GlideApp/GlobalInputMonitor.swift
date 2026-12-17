import CoreGraphics
import Foundation

/// Passive `CGEventTap` for:
/// - `Esc Esc` (within 0.75s) -> instant emergency kill switch
/// - `⌃Space` (hold/release) -> zero-wait push-to-talk
/// - `⌃⌥Space` -> toggle Glide floating pill
/// Never intercepts or logs typed characters.
public final class GlobalInputMonitor: @unchecked Sendable {
    public var onEmergencyStop: (@Sendable () -> Void)?
    public var onToggleOverlay: (@Sendable () -> Void)?
    public var onPTTStart: (@Sendable () -> Void)?
    public var onPTTStop: (@Sendable () -> Void)?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var lastEscTime: TimeInterval = 0
    private var pttActive = false

    public init() {}

    public func start() {
        guard CGPreflightListenEventAccess() else { return }
        let mask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<GlobalInputMonitor>.fromOpaque(refcon).takeUnretainedValue()
                monitor.handle(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        ) else { return }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    public func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
    }

    private func handle(type: CGEventType, event: CGEvent) {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

        if type == .flagsChanged {
            if pttActive && !flags.contains(.maskControl) {
                pttActive = false
                onPTTStop?()
            }
            return
        }

        if type == .keyUp {
            if pttActive && keyCode == 49 {
                pttActive = false
                onPTTStop?()
            }
            return
        }

        guard type == .keyDown, !isRepeat else { return }

        // Esc (53) twice within 0.75s -> instant emergency stop.
        if keyCode == 53 && flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty {
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastEscTime <= 0.75 {
                lastEscTime = 0
                onEmergencyStop?()
            } else {
                lastEscTime = now
            }
            return
        }

        // Control + Option + Space (49) -> toggle Glide overlay.
        if keyCode == 49 && flags.contains([.maskControl, .maskAlternate]) {
            onToggleOverlay?()
            return
        }

        // Control + Space (49, without Option/Command) -> zero-wait push-to-talk.
        if keyCode == 49 && flags.contains(.maskControl) && flags.intersection([.maskAlternate, .maskCommand]).isEmpty {
            if !pttActive {
                pttActive = true
                onPTTStart?()
            }
        }
    }
}
