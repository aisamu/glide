import Foundation

public struct ScreenSnapshot: Codable, Sendable {
    public var timestamp: Date
    public var appName: String
    public var bundleIdentifier: String?
    public var pid: Int32
    public var windowTitle: String
    public var displayBounds: ScreenRect
    public var scaleFactor: Double
    public var elements: [ScreenElement]
    public var frameHash: UInt64?
    public var changedRegions: [ScreenRect]
    public var usedOCR: Bool
    public var isPractice: Bool
    public var focusedIsSecure: Bool

    public init(
        timestamp: Date = Date(),
        appName: String,
        bundleIdentifier: String? = nil,
        pid: Int32 = 0,
        windowTitle: String = "",
        displayBounds: ScreenRect,
        scaleFactor: Double = 2.0,
        elements: [ScreenElement] = [],
        frameHash: UInt64? = nil,
        changedRegions: [ScreenRect] = [],
        usedOCR: Bool = false,
        isPractice: Bool = false,
        focusedIsSecure: Bool = false
    ) {
        self.timestamp = timestamp
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.pid = pid
        self.windowTitle = windowTitle
        self.displayBounds = displayBounds
        self.scaleFactor = scaleFactor
        self.elements = elements
        self.frameHash = frameHash
        self.changedRegions = changedRegions
        self.usedOCR = usedOCR
        self.isPractice = isPractice
        self.focusedIsSecure = focusedIsSecure
    }

    /// Formats a full compact digest (zero pixels, ~150-450 tokens).
    public func compactDigest(maxElements: Int = 90) -> String {
        var lines: [String] = []
        let cleanTitle = SecretScrubber.scrub(windowTitle)
        let titlePart = cleanTitle.isEmpty ? "" : " — \"\(cleanTitle.prefix(80))\""
        lines.append("APP: \(appName)\(titlePart) | \(Int(displayBounds.width))x\(Int(displayBounds.height))")
        if focusedIsSecure {
            lines.append("NOTE: focused field is a password/secure field (never type passwords)")
        }
        let capped = elements.prefix(maxElements)
        for el in capped {
            lines.append(el.compactLine())
        }
        if elements.count > maxElements {
            lines.append("... +\(elements.count - maxElements) more controls")
        }
        return lines.joined(separator: "\n")
    }

    /// Formats an incremental delta compared to `previous`, slashing repeated-step tokens by ~70-90%.
    public func deltaDigest(from previous: ScreenSnapshot?, maxElements: Int = 90) -> String {
        guard let prev = previous, prev.appName == appName, prev.windowTitle == windowTitle, prev.pid == pid else {
            return compactDigest(maxElements: maxElements)
        }
        let prevMap = Dictionary(uniqueKeysWithValues: prev.elements.map { ($0.fingerprint, $0) })
        let currSet = Set(elements.map(\.fingerprint))

        var added: [ScreenElement] = []
        var changed: [ScreenElement] = []
        for el in elements {
            if let old = prevMap[el.fingerprint] {
                if old.value != el.value || old.isFocused != el.isFocused || old.isEnabled != el.isEnabled || old.index != el.index {
                    changed.append(el)
                }
            } else {
                added.append(el)
            }
        }
        let removedCount = prev.elements.count { !currSet.contains($0.fingerprint) }

        if added.isEmpty && changed.isEmpty && removedCount == 0 {
            return "APP: \(appName) (unchanged, \(elements.count) controls)"
        }
        // If most of the tree changed, a fresh digest is clearer and nearly the same length.
        if added.count + changed.count > max(15, elements.count / 2) {
            return compactDigest(maxElements: maxElements)
        }

        var lines = ["DELTA APP: \(appName) (+\(added.count) ~\(changed.count) -\(removedCount))"]
        for el in (added + changed).prefix(maxElements) {
            lines.append("+ " + el.compactLine())
        }
        return lines.joined(separator: "\n")
    }

    public func element(atIndex index: Int) -> ScreenElement? {
        elements.first { $0.index == index }
    }
}
