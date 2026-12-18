import Foundation

public enum ScrollDirection: String, Codable, Sendable {
    case up, down, left, right
}

public enum WindowTile: String, Codable, Sendable, CaseIterable {
    case left, right, top, bottom
    case topLeft = "top-left"
    case topRight = "top-right"
    case bottomLeft = "bottom-left"
    case bottomRight = "bottom-right"
    case leftThird = "left-third"
    case centerThird = "center-third"
    case rightThird = "right-third"
    case leftTwoThirds = "left-two-thirds"
    case rightTwoThirds = "right-two-thirds"
    case center, maximize, almostMaximize = "almost-maximize"
    case nextDisplay = "next-display"
}

public enum GuideShape: String, Codable, Sendable {
    case ring, arrow, box, label
}

/// Compact one-command-per-line DSL (Freefall-inspired, far fewer tokens than JSON tool calls,
/// and each line executes the instant its newline arrives during streaming).
public enum ActionCommand: Codable, Sendable, Equatable {
    case clickIndex(Int, clicks: Int = 1)
    case clickPoint(x: Double, y: Double, clicks: Int = 1, button: String = "left")
    case clickLabel(String)
    case move(x: Double, y: Double)
    case drag(x1: Double, y1: Double, x2: Double, y2: Double)
    case type(String)
    case press(String)
    case hold(String, seconds: Double)
    case scroll(direction: ScrollDirection, amount: Int)
    case openApp(String)
    case openURL(String)
    case focusApp(String)
    case menu([String])
    case tile(app: String?, layout: WindowTile)
    case shortcut(String, input: String?)
    case raycast(String)
    case wait(seconds: Double)
    case showNumbers
    case hideNumbers
    case guide(shape: GuideShape, target: String, note: String?)
    case say(String)
    case needVision(reason: String)
    case ask(String)
    case done(String)

    public var dslLine: String {
        switch self {
        case .clickIndex(let i, let clicks):
            return clicks == 2 ? "doubleclick #\(i)" : "click #\(i)"
        case .clickPoint(let x, let y, let clicks, let btn):
            let verb = btn == "right" ? "rightclick" : (clicks == 2 ? "doubleclick" : "click")
            return "\(verb) \(Self.safeCoord(x)) \(Self.safeCoord(y))"
        case .clickLabel(let label):
            return "click \"\(label)\""
        case .move(let x, let y):
            return "move \(Self.safeCoord(x)) \(Self.safeCoord(y))"
        case .drag(let x1, let y1, let x2, let y2):
            return "drag \(Self.safeCoord(x1)) \(Self.safeCoord(y1)) \(Self.safeCoord(x2)) \(Self.safeCoord(y2))"
        case .type(let text):
            return "type \"\(text.replacingOccurrences(of: "\"", with: "\\\""))\""
        case .press(let chord):
            return "press \(chord)"
        case .hold(let key, let seconds):
            return "hold \(key) \(String(format: "%.2f", seconds))"
        case .scroll(let dir, let amt):
            return "scroll \(dir.rawValue) \(amt)"
        case .openApp(let app):
            return "open \"\(app)\""
        case .openURL(let url):
            return "open_url \(url)"
        case .focusApp(let app):
            return "focus \"\(app)\""
        case .menu(let path):
            return "menu \"\(path.joined(separator: " > "))\""
        case .tile(let app, let layout):
            if let app, !app.isEmpty { return "tile \"\(app)\" \(layout.rawValue)" }
            return "tile \(layout.rawValue)"
        case .shortcut(let name, let input):
            if let input { return "shortcut \"\(name)\" \"\(input)\"" }
            return "shortcut \"\(name)\""
        case .raycast(let deeplink):
            return "raycast \(deeplink)"
        case .wait(let s):
            return "wait \(String(format: "%.2f", s))"
        case .showNumbers:
            return "numbers on"
        case .hideNumbers:
            return "numbers off"
        case .guide(let shape, let target, let note):
            if let note, !note.isEmpty { return "guide \(shape.rawValue) \"\(target)\" \"\(note)\"" }
            return "guide \(shape.rawValue) \"\(target)\""
        case .say(let text):
            return "say \"\(text)\""
        case .needVision(let reason):
            return "need_vision \"\(reason)\""
        case .ask(let q):
            return "ask \"\(q)\""
        case .done(let summary):
            return summary.isEmpty ? "done" : "done \"\(summary)\""
        }
    }

    /// Parses one DSL line produced by a model, workflow, or CLI.
    public static func parse(line raw: String) -> ActionCommand? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), !trimmed.hasPrefix("//"), !trimmed.hasPrefix("```") else {
            return nil
        }
        // Strip leading bullet or numbering like "1. " or "- "
        let cleaned = trimmed.replacingOccurrences(of: #"^(?:[-*•]\s+|\d+\.\s+)"#, with: "", options: .regularExpression)
        let tokens = tokenize(cleaned)
        guard let verb = tokens.first?.lowercased() else { return nil }
        let rest = Array(tokens.dropFirst())
        let tailText = stripFirstWord(from: cleaned)

        switch verb {
        case "click", "tap":
            return parseClick(rest, clicks: 1, button: "left", quoted: startsQuoted(tailText))
        case "doubleclick", "dblclick", "double-click":
            return parseClick(rest, clicks: 2, button: "left", quoted: startsQuoted(tailText))
        case "rightclick", "right-click":
            return parseClick(rest, clicks: 1, button: "right", quoted: startsQuoted(tailText))
        case "move", "hover":
            if rest.count >= 2, let x = parseFiniteCoord(rest[0]), let y = parseFiniteCoord(rest[1]) {
                return .move(x: x, y: y)
            }
            return nil
        case "drag":
            if rest.count >= 4,
               let x1 = parseFiniteCoord(rest[0]), let y1 = parseFiniteCoord(rest[1]),
               let x2 = parseFiniteCoord(rest[2]), let y2 = parseFiniteCoord(rest[3]) {
                return .drag(x1: x1, y1: y1, x2: x2, y2: y2)
            }
            return nil
        case "type", "type:", "write", "write:":
            let text = rest.count == 1 ? rest[0] : unquote(tailText)
            return text.isEmpty ? nil : .type(text)
        case "press", "key", "hotkey":
            guard !rest.isEmpty else { return nil }
            return .press(rest.joined(separator: "+").lowercased())
        case "hold":
            guard let key = rest.first else { return nil }
            let secs = rest.count >= 2 ? parseFiniteSeconds(rest[1], default: 0.5) : 0.5
            return .hold(key.lowercased(), seconds: min(max(secs, 0.05), 10.0))
        case "scroll":
            guard let d = rest.first.flatMap({ ScrollDirection(rawValue: $0.lowercased()) }) else { return nil }
            let amt = rest.count >= 2 ? (Int(rest[1]) ?? 5) : 5
            return .scroll(direction: d, amount: max(1, min(amt, 50)))
        case "open":
            let target = rest.count == 1 ? rest[0] : unquote(tailText)
            guard !target.isEmpty else { return nil }
            if target.hasPrefix("raycast://") { return .raycast(target) }
            if target.hasPrefix("http://") || target.hasPrefix("https://") { return .openURL(target) }
            return .openApp(target)
        case "open_url", "url", "goto":
            let target = rest.first ?? unquote(tailText)
            return target.isEmpty ? nil : .openURL(target)
        case "focus", "activate", "switch":
            let target = rest.count == 1 ? rest[0] : unquote(tailText)
            return target.isEmpty ? nil : .focusApp(target)
        case "menu":
            let rawPath = rest.count == 1 ? rest[0] : unquote(tailText)
            let parts = rawPath.components(separatedBy: ">").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return parts.isEmpty ? nil : .menu(parts)
        case "tile", "window":
            if rest.count == 1, let layout = WindowTile(rawValue: rest[0].lowercased()) {
                return .tile(app: nil, layout: layout)
            }
            if rest.count >= 2, let layout = WindowTile(rawValue: rest.last!.lowercased()) {
                let app = rest.dropLast().joined(separator: " ")
                return .tile(app: app.isEmpty ? nil : app, layout: layout)
            }
            return nil
        case "shortcut":
            guard let name = rest.first else { return nil }
            let input = rest.count >= 2 ? rest.dropFirst().joined(separator: " ") : nil
            return .shortcut(name, input: input)
        case "raycast":
            let target = rest.first ?? unquote(tailText)
            return target.isEmpty ? nil : .raycast(target)
        case "wait", "sleep":
            let secs = rest.first.map { parseFiniteSeconds($0, default: 0.5) } ?? 0.5
            return .wait(seconds: min(max(secs, 0.05), 30.0))
        case "numbers":
            if rest.first?.lowercased() == "off" || rest.first?.lowercased() == "hide" { return .hideNumbers }
            return .showNumbers
        case "guide", "point", "circle", "label", "highlight":
            let defaultShape: GuideShape = (verb == "circle" ? .ring : (verb == "point" ? .arrow : .label))
            if let first = rest.first, let explicitShape = GuideShape(rawValue: first.lowercased()), rest.count >= 2 {
                let target = rest[1]
                let note = rest.count >= 3 ? rest.dropFirst(2).joined(separator: " ") : nil
                return .guide(shape: explicitShape, target: target, note: note)
            }
            guard let target = rest.first else { return nil }
            let note = rest.count >= 2 ? rest.dropFirst().joined(separator: " ") : nil
            return .guide(shape: defaultShape, target: target, note: note)
        case "say", "speak", "reply":
            let text = rest.count == 1 ? rest[0] : unquote(tailText)
            return text.isEmpty ? nil : .say(text)
        case "need_vision", "screenshot", "look":
            return .needVision(reason: rest.isEmpty ? "visual check requested" : unquote(tailText))
        case "ask":
            let q = rest.count == 1 ? rest[0] : unquote(tailText)
            return q.isEmpty ? nil : .ask(q)
        case "done", "finish":
            return .done(rest.isEmpty ? "" : unquote(tailText))
        default:
            return nil
        }
    }

    private static func safeCoord(_ v: Double) -> String {
        guard v.isFinite else { return "0" }
        let clamped = max(-65_536.0, min(65_536.0, v.rounded()))
        return String(Int(clamped))
    }

    private static func parseFiniteCoord(_ s: String) -> Double? {
        guard let v = Double(s), v.isFinite, abs(v) <= 65_536 else { return nil }
        return v
    }

    private static func parseFiniteSeconds(_ s: String, default fallback: Double) -> Double {
        guard let v = Double(s.replacingOccurrences(of: "s", with: "")), v.isFinite else { return fallback }
        return v
    }

    /// A quoted target is always a label, so `click "4"` presses the button labelled 4, not element #4.
    private static func startsQuoted(_ tail: String) -> Bool {
        tail.hasPrefix("\"") || tail.hasPrefix("'")
    }

    private static func parseClick(_ rest: [String], clicks: Int, button: String, quoted: Bool) -> ActionCommand? {
        guard !rest.isEmpty else { return nil }
        if rest.count == 1 {
            let tok = rest[0]
            if quoted { return .clickLabel(tok) }
            if tok.hasPrefix("#"), let idx = Int(tok.dropFirst()) {
                return .clickIndex(idx, clicks: clicks)
            }
            if let idx = Int(tok), idx > 0 {
                return .clickIndex(idx, clicks: clicks)
            }
            return .clickLabel(tok)
        }
        if rest.count >= 2, let x = parseFiniteCoord(rest[0]), let y = parseFiniteCoord(rest[1]) {
            return .clickPoint(x: x, y: y, clicks: clicks, button: button)
        }
        return .clickLabel(rest.joined(separator: " "))
    }

    private static func stripFirstWord(from s: String) -> String {
        guard let spaceIdx = s.firstIndex(where: \.isWhitespace) else { return "" }
        return String(s[spaceIdx...]).trimmingCharacters(in: .whitespaces)
    }

    private static func unquote(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.count >= 2, ((t.hasPrefix("\"") && t.hasSuffix("\"")) || (t.hasPrefix("'") && t.hasSuffix("'"))) {
            return String(t.dropFirst().dropLast())
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\n", with: "\n")
        }
        return t
    }

    private static func tokenize(_ s: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuote: Character? = nil
        var escaped = false

        for ch in s {
            if escaped {
                current.append(ch == "n" ? "\n" : ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuote != nil {
                escaped = true
                continue
            }
            if let q = inQuote {
                if ch == q {
                    inQuote = nil
                } else {
                    current.append(ch)
                }
                continue
            }
            if ch == "\"" || ch == "'" {
                inQuote = ch
                continue
            }
            if ch.isWhitespace || ch == "," {
                if !current.isEmpty {
                    result.append(current)
                    current = ""
                }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
