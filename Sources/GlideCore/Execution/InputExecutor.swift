import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

/// Executes OS input via:
/// 1. Background `AXPress` / `AXSetValue` / `AXShowMenu` (zero cursor hijack) whenever possible.
/// 2. `CGEvent` (mouse, drag, scroll, keyboard, hold) with guaranteed modifier release in `defer`.
public enum InputExecutor {
    /// Magic user-data tag applied to every synthetic CGEvent posted by Glide so `GlobalInputMonitor`'s
    /// physical mouse-move kill switch ignores Glide's own cursor moves and clicks.
    public static let syntheticEventTag: Int64 = 0x474C_4944_4553_594E

    public struct Result: Sendable {
        public var ok: Bool
        public var message: String
        public var usedBackgroundAX: Bool
        public var dispatchMs: Double
    }

    public static func execute(
        _ command: ActionCommand,
        mode: DelegationMode,
        snapshot: ScreenSnapshot?
    ) async -> Result {
        let start = CFAbsoluteTimeGetCurrent()
        let finish: (Bool, String, Bool) -> Result = { ok, msg, bg in
            Result(ok: ok, message: msg, usedBackgroundAX: bg, dispatchMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
        }

        if mode == .dryRun || mode == .guide {
            return finish(true, "Dry-run: \(command.dslLine)", false)
        }

        let preferBackground = (mode == .background)
        let pid = snapshot?.pid ?? 0

        switch command {
        case .clickIndex(let idx, let clicks):
            guard let el = snapshot?.element(atIndex: idx) else {
                return finish(false, "Control #\(idx) not found in snapshot.", false)
            }
            if clicks == 1 && pid > 0, (preferBackground || el.source == .accessibility) {
                if let ax = AccessibilityReader.elementAtPoint(pid: pid, x: el.frame.midX, y: el.frame.midY),
                   AccessibilityReader.press(ax) {
                    return finish(true, "Pressed \"\(el.label)\" (#\(idx)) in background.", true)
                }
            }
            let ok = postClick(x: el.frame.midX, y: el.frame.midY, clicks: clicks, button: "left")
            return finish(ok, ok ? "Clicked \"\(el.label)\" (#\(idx))." : "Failed to click #\(idx).", false)

        case .clickPoint(let x, let y, let clicks, let button):
            guard x.isFinite, y.isFinite, abs(x) <= 65_536, abs(y) <= 65_536 else {
                return finish(false, "Invalid click coordinates.", false)
            }
            if clicks == 1 && button == "left" && preferBackground && pid > 0 {
                if let ax = AccessibilityReader.elementAtPoint(pid: pid, x: x, y: y),
                   AccessibilityReader.press(ax) {
                    return finish(true, "Pressed control at (\(Int(x)),\(Int(y))) in background.", true)
                }
            }
            let ok = postClick(x: x, y: y, clicks: clicks, button: button)
            return finish(ok, ok ? "Clicked (\(Int(x)),\(Int(y)))." : "Failed to click (\(Int(x)),\(Int(y))).", false)

        case .clickLabel(let label):
            if let snap = snapshot {
                let (match, _) = AccessibilityReader.match(query: label, in: snap.elements)
                if let match {
                    return await execute(.clickIndex(match.index, clicks: 1), mode: mode, snapshot: snap)
                }
                if let idx = Int(label), snap.element(atIndex: idx) != nil {
                    return await execute(.clickIndex(idx, clicks: 1), mode: mode, snapshot: snap)
                }
            }
            if pid > 0, let menuEl = AccessibilityReader.findMenuItem(pid: pid, path: [label]) {
                let ok = AccessibilityReader.press(menuEl)
                return finish(ok, ok ? "Triggered menu '\(label)'." : "Failed menu '\(label)'.", true)
            }
            return finish(false, "No visible control matched '\(label)'.", false)

        case .move(let x, let y):
            guard x.isFinite, y.isFinite, abs(x) <= 65_536, abs(y) <= 65_536 else {
                return finish(false, "Invalid move coordinates.", false)
            }
            let ok = postMouseMove(x: x, y: y)
            return finish(ok, ok ? "Moved pointer to (\(Int(x)),\(Int(y)))." : "Move failed.", false)

        case .drag(let x1, let y1, let x2, let y2):
            guard [x1, y1, x2, y2].allSatisfy({ $0.isFinite && abs($0) <= 65_536 }) else {
                return finish(false, "Invalid drag coordinates.", false)
            }
            let ok = await postDrag(x1: x1, y1: y1, x2: x2, y2: y2)
            return finish(ok, ok ? "Dragged (\(Int(x1)),\(Int(y1))) → (\(Int(x2)),\(Int(y2)))." : "Drag failed.", false)

        case .type(let text):
            // Double-check live focused element is not secure.
            if pid > 0 {
                let appEl = AXUIElementCreateApplication(pid)
                if let focused = AccessibilityReader.copyElement(appEl, attr: kAXFocusedUIElementAttribute as CFString),
                   AccessibilityReader.isSecure(focused) {
                    return finish(false, "Blocked typing into a password/secure field.", false)
                }
            }
            let ok = postUnicodeText(text)
            return finish(ok, ok ? "Typed \(text.count) characters." : "Typing failed.", false)

        case .press(let chord):
            let ok = await postChord(chord, pid: preferBackground && pid > 0 ? pid : nil)
            return finish(ok, ok ? "Pressed \(chord)." : "Unknown key chord '\(chord)'.", preferBackground && pid > 0)

        case .hold(let key, let seconds):
            guard let keyCode = await resolveKeyCode(for: key.lowercased()) else {
                return finish(false, "Unknown key '\(key)'.", false)
            }
            let source = CGEventSource(stateID: .hidSystemState)
            let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
            let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
            down?.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
            up?.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
            defer { up?.post(tap: .cghidEventTap) }
            down?.post(tap: .cghidEventTap)
            try? await Task.sleep(for: .seconds(seconds))
            return finish(true, "Held \(key) for \(String(format: "%.2f", seconds))s.", false)

        case .scroll(let direction, let amount):
            let delta = Int32(amount * 3)
            let dy: Int32 = direction == .down ? -delta : (direction == .up ? delta : 0)
            let dx: Int32 = direction == .right ? -delta : (direction == .left ? delta : 0)
            let source = CGEventSource(stateID: .hidSystemState)
            guard let ev = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else {
                return finish(false, "Scroll event creation failed.", false)
            }
            ev.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
            ev.post(tap: .cghidEventTap)
            return finish(true, "Scrolled \(direction.rawValue) (\(amount)).", false)

        case .openApp(let name):
            let r = MacOSBridge.openApp(name)
            return finish(r.ok, r.message, true)

        case .openURL(let url):
            let r = MacOSBridge.openURL(url)
            return finish(r.ok, r.message, true)

        case .focusApp(let name):
            let r = MacOSBridge.focusApp(name)
            return finish(r.ok, r.message, true)

        case .menu(let path):
            let targetPid = pid > 0 ? pid : (NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
            guard targetPid > 0, let item = AccessibilityReader.findMenuItem(pid: targetPid, path: path) else {
                return finish(false, "Menu item '\(path.joined(separator: " > "))' not found.", false)
            }
            let ok = AccessibilityReader.press(item)
            return finish(ok, ok ? "Selected menu '\(path.joined(separator: " > "))'." : "Menu click failed.", true)

        case .tile(let app, let layout):
            let r = WindowManager.tile(appName: app, layout: layout)
            return finish(r.ok, r.message, true)

        case .shortcut(let name, let input):
            let r = MacOSBridge.runShortcut(name: name, input: input)
            return finish(r.ok, r.message, true)

        case .raycast(let deeplink):
            let r = MacOSBridge.openRaycast(deeplink)
            return finish(r.ok, r.message, true)

        case .wait(let secs):
            try? await Task.sleep(for: .seconds(secs))
            return finish(true, "Waited \(String(format: "%.2f", secs))s.", true)

        case .showNumbers, .hideNumbers, .guide, .say, .needVision, .ask, .done:
            return finish(true, command.dslLine, true)
        }
    }

    // MARK: - CGEvent helpers

    private static func postMouseMove(x: Double, y: Double) -> Bool {
        let pt = CGPoint(x: x, y: y)
        guard let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) else {
            return false
        }
        ev.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
        ev.post(tap: .cghidEventTap)
        return true
    }

    private static func postClick(x: Double, y: Double, clicks: Int, button: String) -> Bool {
        let pt = CGPoint(x: x, y: y)
        let isRight = button == "right"
        let downType: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
        let btn: CGMouseButton = isRight ? .right : .left
        let src = CGEventSource(stateID: .hidSystemState)

        for n in 1...max(1, clicks) {
            guard let down = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: pt, mouseButton: btn),
                  let up = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: pt, mouseButton: btn) else {
                return false
            }
            down.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
            up.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
            down.setIntegerValueField(.mouseEventClickState, value: Int64(n))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(n))
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
        return true
    }

    private static func postDrag(x1: Double, y1: Double, x2: Double, y2: Double) async -> Bool {
        let startPt = CGPoint(x: x1, y: y1)
        let endPt = CGPoint(x: x2, y: y2)
        let src = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: startPt, mouseButton: .left),
              let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: endPt, mouseButton: .left) else {
            return false
        }
        down.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
        up.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
        defer { up.post(tap: .cghidEventTap) }
        down.post(tap: .cghidEventTap)
        let steps = 10
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            let p = CGPoint(x: x1 + (x2 - x1) * t, y: y1 + (y2 - y1) * t)
            if let dragEv = CGEvent(mouseEventSource: src, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left) {
                dragEv.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
                dragEv.post(tap: .cghidEventTap)
            }
            try? await Task.sleep(for: .milliseconds(12))
        }
        return true
    }

    private static func postUnicodeText(_ text: String) -> Bool {
        let src = CGEventSource(stateID: .hidSystemState)
        // Chunk into <=16 UTF-16 code units per event for universal macOS app compatibility.
        let units = Array(text.utf16)
        var offset = 0
        while offset < units.count {
            let end = min(offset + 16, units.count)
            var slice = Array(units[offset..<end])
            guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) else {
                return false
            }
            down.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
            up.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
            down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
            up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            offset = end
        }
        return true
    }

    private static func postChord(_ chord: String, pid: Int32?) async -> Bool {
        let parts = chord.lowercased().split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces) }
        var flags: CGEventFlags = []
        var keyName: String?

        for p in parts {
            switch p {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "ctrl", "control": flags.insert(.maskControl)
            case "opt", "option", "alt": flags.insert(.maskAlternate)
            case "shift": flags.insert(.maskShift)
            case "fn": flags.insert(.maskSecondaryFn)
            default: keyName = p
            }
        }
        guard let keyName, let code = await resolveKeyCode(for: keyName) else { return false }
        let src = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) else {
            return false
        }
        down.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
        up.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
        down.flags = flags
        up.flags = flags

        let clear = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false)
        clear?.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
        clear?.flags = []
        defer {
            if let pid {
                up.postToPid(pid)
                clear?.postToPid(pid)
            } else {
                up.post(tap: .cghidEventTap)
                clear?.post(tap: .cghidEventTap)
            }
        }
        if let pid {
            down.postToPid(pid)
        } else {
            down.post(tap: .cghidEventTap)
        }
        return true
    }

    /// Resolves a key name using the active macOS keyboard layout (so `cmd+a` stays `a` on AZERTY/QWERTZ),
    /// falling back to fixed US QWERTY virtual keycodes for named keys or headless environments.
    public static func resolveKeyCode(for keyName: String) async -> CGKeyCode? {
        let lower = keyName.lowercased()
        if lower.count == 1, let ch = lower.first, ch.isASCII {
            if let mapped = await KeyboardLayoutResolver.shared.keyCode(for: ch) {
                return mapped
            }
        }
        return keyCodeMap[lower]
    }

    private static let keyCodeMap: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
        "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36, "enter": 36,
        "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
        "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50, "backspace": 51, "delete": 51,
        "esc": 53, "escape": 53, "f5": 96, "f6": 97, "f7": 98, "f3": 99, "f8": 100,
        "f9": 101, "f11": 103, "f10": 109, "f12": 111, "home": 115, "pageup": 116,
        "forwarddelete": 117, "f4": 118, "end": 119, "f2": 120, "pagedown": 121, "f1": 122,
        "left": 123, "right": 124, "down": 125, "up": 126,
    ]
}

/// Cached character-to-virtual-keycode resolver using Carbon HIToolbox (`TIS` + `UCKeyTranslate`).
@MainActor
private final class KeyboardLayoutResolver {
    static let shared = KeyboardLayoutResolver()

    private var cachedSourceID: String?
    private var cachedMap: [Character: CGKeyCode] = [:]

    func keyCode(for char: Character) -> CGKeyCode? {
        guard let source = currentLayoutSource() else { return nil }
        let sourceID = layoutID(for: source)
        if sourceID != cachedSourceID {
            cachedSourceID = sourceID
            cachedMap = buildMap(from: source)
        }
        return cachedMap[char]
    }

    private func currentLayoutSource() -> TISInputSource? {
        if let current = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
           TISGetInputSourceProperty(current, kTISPropertyUnicodeKeyLayoutData) != nil {
            return current
        }
        return TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
    }

    private func layoutID(for source: TISInputSource) -> String {
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return "" }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }

    private func buildMap(from source: TISInputSource) -> [Character: CGKeyCode] {
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return [:] }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        var map: [Character: CGKeyCode] = [:]
        let kbdType = UInt32(LMGetKbdType())

        data.withUnsafeBytes { raw in
            guard let layoutPtr = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
            for code in UInt16(0)..<UInt16(128) {
                // Skip numpad / modifier / function ranges so main-row keys win.
                if (65...92).contains(code) || (96...126).contains(code) { continue }
                var deadKeyState: UInt32 = 0
                var chars = [UniChar](repeating: 0, count: 4)
                var actualLen = 0
                let status = UCKeyTranslate(
                    layoutPtr,
                    code,
                    UInt16(kUCKeyActionDown),
                    0,
                    kbdType,
                    OptionBits(kUCKeyTranslateNoDeadKeysMask),
                    &deadKeyState,
                    chars.count,
                    &actualLen,
                    &chars
                )
                guard status == noErr, actualLen == 1, let scalar = UnicodeScalar(chars[0]) else { continue }
                let ch = Character(String(scalar).lowercased())
                if map[ch] == nil {
                    map[ch] = CGKeyCode(code)
                }
            }
        }
        return map
    }
}
