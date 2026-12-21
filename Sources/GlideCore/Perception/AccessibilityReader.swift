import AppKit
import ApplicationServices
import Foundation

public struct AXLookupResult: Sendable {
    public var element: ScreenElement
    public var pid: Int32
}

/// Fast macOS Accessibility (AXUIElement) tree reader for the active window & menu bar.
/// Enables Tier-1 zero-screenshot, zero-token control resolution and background `AXPress`.
public enum AccessibilityReader {
    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXSecureTextField",
        "AXComboBox", "AXLink", "AXMenuItem", "AXCheckBox", "AXRadioButton",
        "AXPopUpButton", "AXMenuButton", "AXTab", "AXSlider", "AXSwitch", "AXToggle",
        "AXDisclosureTriangle", "AXIncrementor",
    ]

    private static let readableRoles: Set<String> = [
        "AXStaticText", "AXHeading", "AXCell", "AXRow", "AXImage",
    ]

    nonisolated(unsafe) private static let pass1Attrs: CFArray = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXHiddenAttribute,
        kAXChildrenAttribute,
    ] as CFArray

    nonisolated(unsafe) private static let pass2Attrs: CFArray = [
        kAXPositionAttribute,
        kAXSizeAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        "AXPlaceholderValue",
        kAXHelpAttribute,
        kAXValueAttribute,
        kAXEnabledAttribute,
    ] as CFArray

    public static func frontmostApp() -> NSRunningApplication? {
        NSWorkspace.shared.frontmostApplication
    }

    public static func readFrontmost(
        maxNodes: Int = 180,
        maxDepth: Int = 10,
        includeStaticText: Bool = true,
        excludedBundleIDs: [String] = PrivacyPolicy.defaultExcludedBundleIDs
    ) -> (app: String, bundleID: String?, pid: Int32, windowTitle: String, focusedIsSecure: Bool, elements: [ScreenElement]) {
        guard let app = frontmostApp() else {
            return ("Unknown", nil, 0, "", false, [])
        }
        return readApplication(
            pid: app.processIdentifier,
            appName: app.localizedName ?? "App",
            bundleID: app.bundleIdentifier,
            maxNodes: maxNodes,
            maxDepth: maxDepth,
            includeStaticText: includeStaticText,
            excludedBundleIDs: excludedBundleIDs
        )
    }

    public static func readApplication(
        pid: Int32,
        appName: String,
        bundleID: String?,
        maxNodes: Int = 180,
        maxDepth: Int = 10,
        includeStaticText: Bool = true,
        excludedBundleIDs: [String] = PrivacyPolicy.defaultExcludedBundleIDs
    ) -> (app: String, bundleID: String?, pid: Int32, windowTitle: String, focusedIsSecure: Bool, elements: [ScreenElement]) {
        if PrivacyPolicy.isPrivacyProtected(appName: appName, bundleID: bundleID, excludedBundleIDs: excludedBundleIDs) {
            return (appName, bundleID, pid, "", true, [])
        }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.25)

        var windowTitle = ""
        let focusedWin = copyElement(appEl, attr: kAXFocusedWindowAttribute as CFString)
            ?? copyElement(appEl, attr: kAXMainWindowAttribute as CFString)
        if let win = focusedWin {
            windowTitle = copyString(win, attr: kAXTitleAttribute as CFString) ?? ""
        }

        var focusedIsSecure = false
        var focusedElementRef: AXUIElement?
        if let focused = copyElement(appEl, attr: kAXFocusedUIElementAttribute as CFString) {
            focusedElementRef = focused
            let fRole = copyString(focused, attr: kAXRoleAttribute as CFString) ?? ""
            let fSubrole = copyString(focused, attr: kAXSubroleAttribute as CFString) ?? ""
            focusedIsSecure = fRole == "AXSecureTextField" || fSubrole == "AXSecureTextField"
        }

        var results: [ScreenElement] = []
        var visited = 0
        let root = focusedWin ?? appEl
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var head = 0

        while head < queue.count && results.count < maxNodes && visited < 1200 {
            let (node, depth) = queue[head]
            head += 1
            visited += 1
            if depth > maxDepth { continue }

            let p1 = copyMultiple(node, attrs: pass1Attrs)
            let role = (p1[0] as? String) ?? ""
            let subrole = (p1[1] as? String) ?? ""
            if (p1[2] as? Bool) == true { continue }

            let isSecure = role == "AXSecureTextField" || subrole == "AXSecureTextField"
            let isInteractive = interactiveRoles.contains(role)
            let isReadable = includeStaticText && readableRoles.contains(role)

            if isInteractive || isReadable {
                let p2 = copyMultiple(node, attrs: pass2Attrs)
                if let frame = extractFrame(posRef: p2[0], sizeRef: p2[1]), frame.width >= 4, frame.height >= 4 {
                    let title = (p2[2] as? String) ?? ""
                    let desc = (p2[3] as? String) ?? ""
                    let placeholder = (p2[4] as? String) ?? ""
                    let help = (p2[5] as? String) ?? ""
                    let rawVal: String?
                    if isSecure {
                        rawVal = nil
                    } else if let s = p2[6] as? String {
                        rawVal = s
                    } else if let n = p2[6] as? NSNumber {
                        rawVal = n.stringValue
                    } else {
                        rawVal = nil
                    }

                    let label = [title, desc, placeholder, (role == "AXStaticText" ? (rawVal ?? "") : ""), help]
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .first { !$0.isEmpty } ?? ""

                    if !label.isEmpty || isInteractive {
                        let enabled = (p2[7] as? Bool) ?? true
                        let isFocused = focusedElementRef.map { CFEqual($0, node) } ?? false
                        results.append(ScreenElement(
                            index: 0,
                            role: isSecure ? "AXSecureTextField" : role,
                            label: label,
                            value: role == "AXStaticText" ? nil : rawVal,
                            frame: frame,
                            source: .accessibility,
                            isEnabled: enabled,
                            isFocused: isFocused,
                            isSecure: isSecure
                        ))
                    }
                }
            }

            if depth < maxDepth {
                let children = (p1[3] as? [AXUIElement]) ?? []
                for child in children.prefix(80) {
                    queue.append((child, depth + 1))
                }
            }
        }

        return (appName, bundleID, pid, windowTitle, focusedIsSecure, results)
    }

    /// Collects normalized titles of all `AXMenuItem` entries in the app's menu bar for `AXLiveCache`.
    public static func collectMenuTitles(pid: Int32) -> [String] {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.25)
        guard let menuBar = copyElement(appEl, attr: kAXMenuBarAttribute as CFString) else { return [] }
        var titles: [String] = []
        collectMenuTitlesRecursive(root: menuBar, depth: 0, into: &titles)
        return titles
    }

    private static func collectMenuTitlesRecursive(root: AXUIElement, depth: Int, into out: inout [String]) {
        guard depth < 4, out.count < 400 else { return }
        for child in menuChildren(of: root) {
            let p1 = copyMultiple(child, attrs: menuAttrPair)
            let role = (p1[0] as? String) ?? ""
            if role == "AXMenuItem", let rawTitle = p1[1] as? String {
                let norm = normalizeLabel(rawTitle)
                if !norm.isEmpty { out.append(norm) }
            }
            collectMenuTitlesRecursive(root: child, depth: depth + 1, into: &out)
        }
    }

    nonisolated(unsafe) private static let menuAttrPair: CFArray = [
        kAXRoleAttribute,
        kAXTitleAttribute,
    ] as CFArray

    /// Walks the frontmost app's AXMenuBar without opening any visual menus (~5-12 ms).
    public static func findMenuItem(pid: Int32, path: [String]) -> AXUIElement? {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.25)
        guard let menuBar = copyElement(appEl, attr: kAXMenuBarAttribute as CFString) else { return nil }
        guard !path.isEmpty else { return nil }

        let normalized = path.map { $0.lowercased().trimmingCharacters(in: .whitespaces) }

        if normalized.count == 1 {
            return searchMenuRecursive(root: menuBar, query: normalized[0], depth: 0)
        }

        var current: AXUIElement = menuBar
        for segment in normalized {
            let candidates = menuChildren(of: current)
            guard let match = candidates.first(where: { el in
                let t = (copyString(el, attr: kAXTitleAttribute as CFString) ?? "").lowercased()
                return t == segment || t.hasPrefix(segment) || t.contains(segment)
            }) else {
                return nil
            }
            current = match
        }
        return current
    }

    private static func searchMenuRecursive(root: AXUIElement, query: String, depth: Int) -> AXUIElement? {
        guard depth < 4 else { return nil }
        for child in menuChildren(of: root) {
            let title = (copyString(child, attr: kAXTitleAttribute as CFString) ?? "")
                .lowercased()
                .replacingOccurrences(of: "…", with: "")
                .trimmingCharacters(in: .whitespaces)
            let role = copyString(child, attr: kAXRoleAttribute as CFString) ?? ""
            if role == "AXMenuItem" && (title == query || title.hasPrefix(query) || title.contains(query)) {
                return child
            }
            if let found = searchMenuRecursive(root: child, query: query, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    private static func menuChildren(of element: AXUIElement) -> [AXUIElement] {
        var out: [AXUIElement] = []
        for child in copyChildren(element) {
            let role = copyString(child, attr: kAXRoleAttribute as CFString) ?? ""
            if role == "AXMenu" {
                out.append(contentsOf: copyChildren(child))
            } else {
                out.append(child)
            }
        }
        return out
    }

    /// Finds the live AXUIElement at screen coordinates (for background `AXPress` without moving cursor).
    public static func elementAtPoint(pid: Int32, x: Double, y: Double) -> AXUIElement? {
        let appEl = AXUIElementCreateApplication(pid)
        var hit: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(appEl, Float(x), Float(y), &hit)
        guard err == .success else { return nil }
        return hit
    }

    @discardableResult
    public static func press(_ element: AXUIElement) -> Bool {
        AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    @discardableResult
    public static func setValue(_ element: AXUIElement, text: String) -> Bool {
        AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString) == .success
    }

    public static func isSecure(_ element: AXUIElement) -> Bool {
        let role = copyString(element, attr: kAXRoleAttribute as CFString) ?? ""
        let subrole = copyString(element, attr: kAXSubroleAttribute as CFString) ?? ""
        return role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }

    /// Returns ranked matching elements (highest score first) for exact matching or 1-token disambiguation.
    public static func matchAll(query: String, in elements: [ScreenElement]) -> [(element: ScreenElement, score: Int)] {
        let q = normalizeLabel(query)
        guard !q.isEmpty else { return [] }

        var scored: [(ScreenElement, Int)] = []
        for el in elements where el.isEnabled {
            let l = normalizeLabel(el.label)
            guard !l.isEmpty else { continue }
            let interactiveBonus = (el.source == .accessibility && interactiveRoles.contains(el.role)) ? 25 : 0
            if l == q {
                scored.append((el, 100 + interactiveBonus))
            } else if l.hasPrefix(q) || q.hasPrefix(l) {
                scored.append((el, 75 + interactiveBonus))
            } else if l.split(separator: " ").contains(Substring(q)) {
                scored.append((el, 60 + interactiveBonus))
            } else if l.contains(q) {
                scored.append((el, 40 + interactiveBonus))
            }
        }
        scored.sort { $0.1 > $1.1 }
        return scored
    }

    /// Matches a query label against elements, prioritizing exact -> prefix -> word-boundary -> contains.
    /// Returns `(best, isUnique)` so polite exact-label matching never clicks an ambiguous control silently.
    public static func match(query: String, in elements: [ScreenElement]) -> (best: ScreenElement?, isUnique: Bool) {
        let scored = matchAll(query: query, in: elements)
        guard let top = scored.first else { return (nil, false) }
        let ties = scored.dropFirst().filter { $0.score == top.score && abs($0.element.frame.midX - top.element.frame.midX) > 12 }
        return (top.element, ties.isEmpty)
    }

    public static func normalizeLabel(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "…", with: "")
            .replacingOccurrences(of: #"[^\p{L}\p{N}\s]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Low-level AX helpers

    static func copyString(_ el: AXUIElement, attr: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr, &ref) == .success else { return nil }
        return ref as? String
    }

    static func copyValueString(_ el: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &ref) == .success else { return nil }
        if let s = ref as? String { return s }
        if let n = ref as? NSNumber { return n.stringValue }
        return nil
    }

    static func copyBool(_ el: AXUIElement, attr: CFString) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr, &ref) == .success else { return nil }
        return ref as? Bool
    }

    static func copyElement(_ el: AXUIElement, attr: CFString) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr, &ref) == .success, let ref else { return nil }
        return (ref as! AXUIElement)
    }

    static func copyChildren(_ el: AXUIElement) -> [AXUIElement] {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success,
              let arr = ref as? [AXUIElement] else { return [] }
        return arr
    }

    static func copyMultiple(_ el: AXUIElement, attrs: CFArray) -> [CFTypeRef?] {
        let count = CFArrayGetCount(attrs)
        var outRef: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(el, attrs, AXCopyMultipleAttributeOptions(rawValue: 0), &outRef)
        guard err == .success, let arr = outRef, CFArrayGetCount(arr) == count else {
            return [CFTypeRef?](repeating: nil, count: count)
        }
        var result = [CFTypeRef?](repeating: nil, count: count)
        for i in 0..<count {
            guard let ptr = CFArrayGetValueAtIndex(arr, i) else { continue }
            let val = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
            if CFGetTypeID(val) == AXValueGetTypeID() {
                let axv = val as! AXValue
                if AXValueGetType(axv) == .axError { continue }
            }
            result[i] = val
        }
        return result
    }

    static func extractFrame(posRef: CFTypeRef?, sizeRef: CFTypeRef?) -> ScreenRect? {
        guard let posVal = posRef, let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else { return nil }
        return ScreenRect(x: point.x, y: point.y, width: size.width, height: size.height)
    }

    static func copyFrame(_ el: AXUIElement) -> ScreenRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else { return nil }
        return ScreenRect(x: point.x, y: point.y, width: size.width, height: size.height)
    }
}
