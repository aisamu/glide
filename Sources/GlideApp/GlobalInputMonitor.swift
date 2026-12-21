import CoreGraphics
import Foundation
import GlideCore
import os

/// Passive `CGEventTap` for:
/// - `Esc Esc` (within 0.75s) -> instant emergency kill switch
/// - `Option + Esc` -> instant emergency kill switch
/// - Physical mouse movement (`>= 28 pt` while an agent task is actively executing) -> instant kill switch
/// - `⌃Space` (hold/release) -> zero-wait push-to-talk
/// - `⌃⌥Space` -> toggle Glide floating pill
/// Never intercepts or logs typed characters.
public final class GlobalInputMonitor: @unchecked Sendable {
    public var onEmergencyStop: (@Sendable () -> Void)?
    public var onToggleOverlay: (@Sendable () -> Void)?
    public var onPTTStart: (@Sendable () -> Void)?
    public var onPTTStop: (@Sendable () -> Void)?
    /// False until the event tap is installed; every hotkey above is dead while false.
    public private(set) var isActive = false

    private struct MouseKillState: Sendable {
        var agentWorking = false
        var mouseKillEnabled = true
        var anchorPoint: CGPoint?
        var armedAt: CFAbsoluteTime = 0
    }

    private let mouseKillState = OSAllocatedUnfairLock(initialState: MouseKillState())
    private static let mouseKillDistanceThreshold: CGFloat = 28.0
    private static let mouseKillArmGraceSeconds: CFAbsoluteTime = 0.25

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var lastEscTime: TimeInterval = 0
    private var pttActive = false

    public init() {}

    /// Arms or disarms the physical mouse-move kill switch when an agent task starts/ends.
    public func setAgentWorking(_ working: Bool, mouseKillEnabled: Bool = true) {
        let currentPos = working ? CGEvent(source: nil)?.location : nil
        let now = CFAbsoluteTimeGetCurrent()
        mouseKillState.withLock { s in
            s.agentWorking = working
            s.mouseKillEnabled = mouseKillEnabled
            s.anchorPoint = currentPos
            s.armedAt = working ? now : 0
        }
    }

    public func start() {
        guard CGPreflightListenEventAccess() else {
            // Lists Glide under Input Monitoring and prompts once; the tap needs a relaunch after the grant.
            _ = CGRequestListenEventAccess()
            return
        }
        let mask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.mouseMoved.rawValue)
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
        isActive = true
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
        isActive = false
    }

    private func handle(type: CGEventType, event: CGEvent) {
        // Ignore Glide's own synthetic mouse/keyboard events.
        if event.getIntegerValueField(.eventSourceUserData) == InputExecutor.syntheticEventTag {
            return
        }

        if type == .mouseMoved {
            let loc = event.location
            let now = CFAbsoluteTimeGetCurrent()
            let shouldKill: Bool = mouseKillState.withLock { s in
                guard s.agentWorking, s.mouseKillEnabled else { return false }
                if (now - s.armedAt) < Self.mouseKillArmGraceSeconds {
                    s.anchorPoint = loc
                    return false
                }
                guard let anchor = s.anchorPoint else {
                    s.anchorPoint = loc
                    return false
                }
                let dist = hypot(loc.x - anchor.x, loc.y - anchor.y)
                if dist >= Self.mouseKillDistanceThreshold {
                    s.agentWorking = false
                    s.anchorPoint = nil
                    return true
                }
                return false
            }
            if shouldKill {
                onEmergencyStop?()
            }
            return
        }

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

        // Option + Esc (53) -> instant emergency stop.
        if keyCode == 53 && flags.contains(.maskAlternate) && flags.intersection([.maskCommand, .maskControl]).isEmpty {
            lastEscTime = 0
            onEmergencyStop?()
            return
        }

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
