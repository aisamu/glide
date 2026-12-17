import AppKit
import CoreGraphics
import Foundation
import IOKit.pwr_mgt
import Security

public enum MacAvailabilityState: String, Codable, Sendable {
    case awake
    case displayAsleep
    case locked
    case noDisplay
    case noScreenRecording
}

public struct MacPowerSnapshot: Codable, Sendable, Equatable {
    public var state: MacAvailabilityState
    public var screenLocked: Bool
    public var onConsole: Bool
    public var displayAsleep: Bool
    public var onlineDisplayCount: Int
    public var screenRecordingGranted: Bool
    public var accessibilityGranted: Bool
    public var keepAwakeActive: Bool
    public var isAdHocSigned: Bool
    public var message: String
    public var caveatHints: [String]
}

/// Handles the two core macOS remote-control caveats using official Apple APIs:
/// 1. Sleep / display sleep / clamshell: holds `IOPMAssertion` while an iPhone session is active (0 drain when idle)
///    and wakes the display on demand via `IOPMAssertionDeclareUserActivity`.
/// 2. Lock screen / loginwindow: detects `CGSSessionScreenIsLocked` & `com.apple.screenIsLocked`, pauses capture
///    and rejects input cleanly, and guides the user to Apple Screen Sharing (`vnc://`) over Tailscale to unlock.
public final class MacPowerMonitor: @unchecked Sendable {
    public static let shared = MacPowerMonitor()

    private let lock = NSLock()
    private var systemAssertionID: IOPMAssertionID = 0
    private var displayAssertionID: IOPMAssertionID = 0
    private var manualKeepAwake = false
    private var activeClientCount = 0
    private var observing = false
    private var cachedLockedFlag: Bool?
    private var cachedDisplayAsleepFlag: Bool?
    private var listeners: [UUID: @Sendable (MacPowerSnapshot) -> Void] = [:]
    private var tokens: [NSObjectProtocol] = []

    public init() {}

    public func startObserving() {
        let shouldStart: Bool = lock.withLock {
            guard !observing else { return false }
            observing = true
            return true
        }
        guard shouldStart else { return }

        let dnc = DistributedNotificationCenter.default()
        let ws = NSWorkspace.shared.notificationCenter

        let t1 = dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            self?.updateEventFlags(locked: true, asleep: nil)
        }
        let t2 = dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            self?.updateEventFlags(locked: false, asleep: nil)
        }
        let t3 = ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.updateEventFlags(locked: nil, asleep: true)
        }
        let t4 = ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.updateEventFlags(locked: nil, asleep: false)
        }
        let t5 = ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.updateEventFlags(locked: nil, asleep: false)
        }
        lock.withLock {
            tokens = [t1, t2, t3, t4, t5]
        }
    }

    public func stopObserving() {
        let old: [NSObjectProtocol] = lock.withLock {
            observing = false
            let t = tokens
            tokens.removeAll()
            return t
        }
        for tok in old {
            DistributedNotificationCenter.default().removeObserver(tok)
            NSWorkspace.shared.notificationCenter.removeObserver(tok)
        }
        lock.withLock {
            activeClientCount = 0
            manualKeepAwake = false
            reconcileAssertionsLocked()
        }
    }

    @discardableResult
    public func addListener(_ handler: @escaping @Sendable (MacPowerSnapshot) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { listeners[id] = handler }
        return id
    }

    public func removeListener(_ id: UUID) {
        _ = lock.withLock { listeners.removeValue(forKey: id) }
    }

    public func setActiveClientCount(_ count: Int) {
        let changed: Bool = lock.withLock {
            let prev = isKeepAwakeLocked
            activeClientCount = max(0, count)
            reconcileAssertionsLocked()
            return prev != isKeepAwakeLocked
        }
        if changed { notifyListeners() }
    }

    public func setManualKeepAwake(_ enabled: Bool) {
        let changed: Bool = lock.withLock {
            let prev = isKeepAwakeLocked
            manualKeepAwake = enabled
            reconcileAssertionsLocked()
            return prev != isKeepAwakeLocked
        }
        if changed { notifyListeners() }
    }

    public var isKeepAwakeActive: Bool {
        lock.withLock { isKeepAwakeLocked }
    }

    private var isKeepAwakeLocked: Bool {
        systemAssertionID != 0 || displayAssertionID != 0
    }

    /// Official Apple API to wake a sleeping display (equivalent to `caffeinate -u` without spawning a subprocess).
    @discardableResult
    public func wakeDisplay() -> Bool {
        var assertionID: IOPMAssertionID = 0
        let res = IOPMAssertionDeclareUserActivity(
            "Glide remote session wake" as CFString,
            kIOPMUserActiveLocal,
            &assertionID
        )
        if res == kIOReturnSuccess {
            if assertionID != 0 {
                IOPMAssertionRelease(assertionID)
            }
            lock.withLock { cachedDisplayAsleepFlag = false }
            notifyListeners()
            return true
        }
        return false
    }

    public func snapshot() -> MacPowerSnapshot {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let dictLocked = (session?["CGSSessionScreenIsLocked"] as? Bool)
            ?? ((session?["CGSSessionScreenIsLocked"] as? Int) == 1)
        let onConsole = (session?[kCGSessionOnConsoleKey as String] as? Bool) ?? true

        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &displays, &count)
        let mainID = CGMainDisplayID()
        let cgAsleep = count > 0 ? (CGDisplayIsAsleep(mainID) != 0) : true

        let (lockedFlag, asleepFlag, keepAwake): (Bool?, Bool?, Bool) = lock.withLock {
            (cachedLockedFlag, cachedDisplayAsleepFlag, isKeepAwakeLocked)
        }
        let screenLocked = dictLocked || (lockedFlag ?? false)
        let displayAsleep = (asleepFlag ?? cgAsleep) && count > 0
        let sr = CGPreflightScreenCaptureAccess()
        let ax = PermissionManager.check().accessibility
        let adHoc = Self.detectAdHocSigned()

        let state: MacAvailabilityState
        let message: String
        if screenLocked || !onConsole {
            state = .locked
            message = "Mac is locked. macOS blocks screen capture & input at the lock screen."
        } else if count == 0 {
            state = .noDisplay
            message = "No active display detected (clamshell / headless Mac)."
        } else if displayAsleep {
            state = .displayAsleep
            message = "Mac display is asleep. Tap Wake to resume mirroring."
        } else if !sr {
            state = .noScreenRecording
            message = "Screen Recording permission missing. Tap List & Voice still work."
        } else {
            state = .awake
            message = "Ready"
        }

        var hints: [String] = []
        if screenLocked {
            hints.append("Unlock over Tailscale via macOS Screen Sharing (vnc://) — enable System Settings → General → Sharing → Screen Sharing.")
            hints.append("Glide automatically resumes the instant the Mac unlocks.")
        }
        if count == 0 {
            hints.append("For closed-lid clamshell or headless Mac use, attach an HDMI dummy plug or a virtual display (e.g. BetterDisplay).")
        }
        if displayAsleep {
            hints.append("Keep Awake automatically activates while your iPhone is connected; enable 'Wake for network access' for deep sleep.")
        }
        if !sr {
            hints.append("Grant Screen Recording to Glide.app for pixel mirroring; Semantic Tap List mode works with Accessibility alone.")
        }
        if adHoc {
            hints.append("Ad-hoc signed build: set GLIDE_SIGN_IDENTITY to a local Keychain/Apple Development certificate so rebuilds keep TCC permissions.")
        }

        return MacPowerSnapshot(
            state: state,
            screenLocked: screenLocked,
            onConsole: onConsole,
            displayAsleep: displayAsleep,
            onlineDisplayCount: Int(count),
            screenRecordingGranted: sr,
            accessibilityGranted: ax,
            keepAwakeActive: keepAwake,
            isAdHocSigned: adHoc,
            message: message,
            caveatHints: hints
        )
    }

    private func updateEventFlags(locked: Bool?, asleep: Bool?) {
        lock.withLock {
            if let locked { cachedLockedFlag = locked }
            if let asleep { cachedDisplayAsleepFlag = asleep }
        }
        notifyListeners()
    }

    private func notifyListeners() {
        let snap = snapshot()
        let callbacks = lock.withLock { Array(listeners.values) }
        for cb in callbacks { cb(snap) }
    }

    private func reconcileAssertionsLocked() {
        let want = manualKeepAwake || activeClientCount > 0
        if want {
            if systemAssertionID == 0 {
                var id: IOPMAssertionID = 0
                if IOPMAssertionCreateWithName(
                    kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    "Glide remote client connected" as CFString,
                    &id
                ) == kIOReturnSuccess {
                    systemAssertionID = id
                }
            }
            if displayAssertionID == 0 {
                var id: IOPMAssertionID = 0
                if IOPMAssertionCreateWithName(
                    kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    "Glide remote mirror active" as CFString,
                    &id
                ) == kIOReturnSuccess {
                    displayAssertionID = id
                }
            }
        } else {
            if systemAssertionID != 0 {
                IOPMAssertionRelease(systemAssertionID)
                systemAssertionID = 0
            }
            if displayAssertionID != 0 {
                IOPMAssertionRelease(displayAssertionID)
                displayAssertionID = 0
            }
        }
    }

    public static func detectAdHocSigned() -> Bool {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else { return true }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return true }
        let flags = (dict[kSecCodeInfoFlags as String] as? UInt32) ?? 0
        return (flags & SecCodeSignatureFlags.adhoc.rawValue) != 0
    }
}
