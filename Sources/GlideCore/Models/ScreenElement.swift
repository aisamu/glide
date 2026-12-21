import Foundation

public struct ScreenRect: Codable, Sendable, Equatable, Hashable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var midX: Double { x + width / 2.0 }
    public var midY: Double { y + height / 2.0 }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var isEmpty: Bool { width <= 0 || height <= 0 }

    public func contains(x px: Double, y py: Double) -> Bool {
        px >= x && px <= maxX && py >= y && py <= maxY
    }

    public func expanded(by margin: Double) -> ScreenRect {
        ScreenRect(x: x - margin, y: y - margin, width: width + margin * 2, height: height + margin * 2)
    }

    public func intersects(_ other: ScreenRect) -> Bool {
        !(maxX < other.x || other.maxX < x || maxY < other.y || other.maxY < y)
    }

    public func union(_ other: ScreenRect) -> ScreenRect {
        let minX = min(x, other.x)
        let minY = min(y, other.y)
        return ScreenRect(x: minX, y: minY, width: max(maxX, other.maxX) - minX, height: max(maxY, other.maxY) - minY)
    }

    public func clamped(to bounds: ScreenRect) -> ScreenRect {
        let nx = max(bounds.x, min(x, bounds.maxX))
        let ny = max(bounds.y, min(y, bounds.maxY))
        let nx2 = max(nx, min(maxX, bounds.maxX))
        let ny2 = max(ny, min(maxY, bounds.maxY))
        return ScreenRect(x: nx, y: ny, width: nx2 - nx, height: ny2 - ny)
    }
}

public enum ElementSource: String, Codable, Sendable {
    case accessibility
    case menuBar
    case visionOCR
    case practice
    case visual
}

public struct ScreenElement: Codable, Sendable, Equatable, Identifiable {
    /// 1-based short hint number for compact prompting & `show numbers` overlay.
    public var index: Int
    /// Stable fingerprint across frames for incremental delta diffs.
    public var fingerprint: String
    public var role: String
    public var label: String
    public var value: String?
    public var frame: ScreenRect
    public var source: ElementSource
    public var isEnabled: Bool
    public var isFocused: Bool
    public var isSecure: Bool
    public var menuPath: [String]?
    public var confidence: Double

    public var id: String { fingerprint }

    public init(
        index: Int = 0,
        fingerprint: String = "",
        role: String,
        label: String,
        value: String? = nil,
        frame: ScreenRect,
        source: ElementSource,
        isEnabled: Bool = true,
        isFocused: Bool = false,
        isSecure: Bool = false,
        menuPath: [String]? = nil,
        confidence: Double = 1.0
    ) {
        self.index = index
        self.role = role
        self.label = label
        self.value = value
        self.frame = frame
        self.source = source
        self.isEnabled = isEnabled
        self.isFocused = isFocused
        self.isSecure = isSecure
        self.menuPath = menuPath
        self.confidence = confidence
        if fingerprint.isEmpty {
            let rx = Int((frame.x / 8.0).rounded())
            let ry = Int((frame.y / 8.0).rounded())
            self.fingerprint = "\(source.rawValue):\(role):\(label.prefix(40)):\(rx),\(ry)"
        } else {
            self.fingerprint = fingerprint
        }
    }

    public var compactRole: String {
        switch role {
        case "AXButton": return "btn"
        case "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox": return "input"
        case "AXSecureTextField": return "password"
        case "AXLink": return "link"
        case "AXMenuItem": return "menu"
        case "AXCheckBox": return "check"
        case "AXRadioButton": return "radio"
        case "AXPopUpButton", "AXMenuButton": return "select"
        case "AXTab", "AXRadioGroup": return "tab"
        case "AXStaticText": return "text"
        case "AXSlider": return "slider"
        case "AXCell", "AXRow": return "row"
        case "AXImage": return "img"
        case "AXSwitch", "AXToggle": return "toggle"
        default:
            return role.replacingOccurrences(of: "AX", with: "").lowercased()
        }
    }

    /// Ultra-compact single-line representation to minimize prompt tokens (~8-14 tokens/node).
    /// Always runs `SecretScrubber.scrub` (~50 ns fast-skip on normal UI labels) so secrets never enter prompts.
    public func compactLine() -> String {
        var out = "[\(index)] \(compactRole)"
        let rawLabel = label.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        let cleanLabel = SecretScrubber.scrub(rawLabel)
        if !cleanLabel.isEmpty {
            out += " \"\(cleanLabel.prefix(64))\""
        }
        if !isSecure, let val = value, !val.isEmpty, val != rawLabel {
            let cleanVal = SecretScrubber.scrub(val.replacingOccurrences(of: "\n", with: " ")).prefix(48)
            out += " val=\"\(cleanVal)\""
        }
        if isFocused { out += " *focus" }
        if !isEnabled { out += " !disabled" }
        if isSecure { out += " !secure" }
        out += " (\(Int(frame.midX.rounded())),\(Int(frame.midY.rounded())))"
        return out
    }
}
