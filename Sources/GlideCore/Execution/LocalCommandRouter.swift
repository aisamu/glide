import Foundation

/// Tier-0 zero-token, sub-millisecond deterministic local command router.
/// Handles multilingual scroll/nav, relative repeats ("again", "a little more"),
/// window tiling, Raycast deeplinks, saved workflows, and polite-phrase stripping.
public actor LocalCommandRouter {
    private var lastScrollDirection: ScrollDirection = .down
    private var lastScrollAmount: Int = 6
    private var lastCommand: ActionCommand?

    public init() {}

    public func route(_ rawInput: String, workflows: [SavedWorkflow] = []) -> [ActionCommand]? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Strip wake-word (including common STT slips like "glidewell"), fillers, politeness, and trailing punctuation.
        let cleaned = stripPoliteness(trimmed)
        guard !cleaned.isEmpty else { return nil }
        let noPunct = cleaned
        let lower = cleaned.lowercased()
        for wf in workflows {
            let trig = wf.trigger.lowercased().trimmingCharacters(in: .whitespaces)
            guard !trig.isEmpty else { continue }
            if lower == trig {
                let cmds = wf.render(argument: nil)
                if !cmds.isEmpty { return remember(cmds) }
            } else if lower.hasPrefix(trig + " ") {
                let arg = String(noPunct.dropFirst(trig.count + 1)).trimmingCharacters(in: .whitespaces)
                let cmds = wf.render(argument: arg)
                if !cmds.isEmpty { return remember(cmds) }
            }
        }

        // 2. Relative / repeat commands.
        let repeatPhrases: Set<String> = ["again", "repeat", "do that again", "one more time", "more"]
        if repeatPhrases.contains(lower), let last = lastCommand {
            return [last]
        }
        if ["a little more", "bit more", "slightly more"].contains(lower) {
            let amt = max(2, lastScrollAmount / 2)
            return remember([.scroll(direction: lastScrollDirection, amount: amt)])
        }

        // 3. Direct numbered click / overlay toggle.
        if ["show numbers", "numbers", "show hints", "hints", "label controls"].contains(lower) {
            return [.showNumbers]
        }
        if ["hide numbers", "clear numbers", "numbers off", "hide hints"].contains(lower) {
            return [.hideNumbers]
        }

        // 4. Multilingual scroll shortcuts (0 tokens, 0 screenshots).
        if matchesAny(lower, ["scroll down", "desplázate hacia abajo", "向下滚动", "下にスクロール", "아래로 스크롤", "مرر للأسفل", "sogeza chini", "fais défiler vers le bas", "nach unten scrollen"]) {
            lastScrollDirection = .down
            lastScrollAmount = lower.contains("lot") || lower.contains("far") ? 14 : 6
            return remember([.scroll(direction: .down, amount: lastScrollAmount)])
        }
        if matchesAny(lower, ["scroll up", "desplázate hacia arriba", "向上滚动", "上にスクロール", "위로 스크롤", "مرر للأعلى", "fais défiler vers le haut", "nach oben scrollen"]) {
            lastScrollDirection = .up
            lastScrollAmount = lower.contains("lot") || lower.contains("far") ? 14 : 6
            return remember([.scroll(direction: .up, amount: lastScrollAmount)])
        }
        if lower == "scroll left" { lastScrollDirection = .left; return remember([.scroll(direction: .left, amount: 6)]) }
        if lower == "scroll right" { lastScrollDirection = .right; return remember([.scroll(direction: .right, amount: 6)]) }

        // 5. Common instant navigation / browser shortcuts.
        let instantChords: [String: String] = [
            "next tab": "ctrl+tab",
            "previous tab": "ctrl+shift+tab",
            "prev tab": "ctrl+shift+tab",
            "new tab": "cmd+t",
            "reopen tab": "cmd+shift+t",
            "reload": "cmd+r",
            "reload the page": "cmd+r",
            "refresh": "cmd+r",
            "refresh the page": "cmd+r",
            "go back": "cmd+[",
            "go forward": "cmd+]",
            "zoom in": "cmd+=",
            "zoom out": "cmd+-",
            "reset zoom": "cmd+0",
            "copy": "cmd+c",
            "paste": "cmd+v",
            "cut": "cmd+x",
            "undo": "cmd+z",
            "redo": "cmd+shift+z",
            "select all": "cmd+a",
            "bold": "cmd+b",
            "make it bold": "cmd+b",
            "italic": "cmd+i",
            "underline": "cmd+u",
            "bigger": "cmd+=",
            "make it bigger": "cmd+=",
            "smaller": "cmd+-",
            "save": "cmd+s",
            "minimize": "cmd+m",
            "hide": "cmd+h",
            "switch app": "cmd+tab",
            "spotlight": "cmd+space",
            "screenshot": "cmd+shift+4",
            "top of page": "cmd+up",
            "bottom of page": "cmd+down",
        ]
        if let chord = instantChords[lower] {
            return remember([.press(chord)])
        }

        // 6. Raycast shortcuts.
        if lower == "open raycast" || lower == "raycast" {
            return remember([.openApp("Raycast")])
        }
        if lower.hasPrefix("raycast://") {
            return remember([.raycast(trimmed)])
        }
        if lower == "confetti" || lower == "raycast confetti" {
            return remember([.raycast("raycast://confetti")])
        }
        if lower == "clipboard history" || lower == "open clipboard" {
            return remember([.raycast("raycast://extensions/raycast/clipboard-history/clipboard-history")])
        }

        // 7. Natural window tiling ("put Safari on the left half", "tile right", "maximize").
        if let tileCmd = parseNaturalTile(lower, original: trimmed) {
            return remember([tileCmd])
        }

        // 8. Chained simple commands joined by " then " or ", then ".
        if lower.contains(" then ") {
            let parts = noPunct.replacingOccurrences(of: #",\s+then\s+"#, with: " then ", options: [.regularExpression, .caseInsensitive])
                .components(separatedBy: " then ")
            var collected: [ActionCommand] = []
            for p in parts {
                let piece = stripPoliteness(p).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: ",")))
                if let sub = instantChords[piece.lowercased()] {
                    collected.append(.press(sub))
                } else if piece.lowercased().hasPrefix("click ") {
                    let t = cleanTargetNoun(String(piece.dropFirst(6)))
                    collected.append(Int(t).map { .clickLabel(String($0)) } ?? .clickLabel(t))
                } else if let parsed = ActionCommand.parse(line: piece) {
                    collected.append(parsed)
                } else {
                    return nil
                }
            }
            if !collected.isEmpty { return remember(collected) }
        }

        // 9. Natural "where is X" / "show me X" / "point to X" -> guide overlay.
        let stripped = stripPoliteness(noPunct)
        let guidePrefixes = ["where is ", "where's ", "point to ", "point at ", "show me ", "circle ", "highlight "]
        for p in guidePrefixes {
            if stripped.lowercased().hasPrefix(p) {
                let target = cleanTargetNoun(String(stripped.dropFirst(p.count)))
                if !target.isEmpty && target.split(separator: " ").count <= 4 {
                    let shape: GuideShape = p == "circle " ? .ring : .arrow
                    return remember([.guide(shape: shape, target: target, note: nil)])
                }
            }
        }

        // 10. Natural "click the X button" / "run shortcut X".
        if stripped.lowercased().hasPrefix("click ") {
            let rawTarget = String(stripped.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            let parts = rawTarget.split(separator: " ")
            if rawTarget.hasPrefix("#"), let num = Int(rawTarget.dropFirst()) {
                return remember([.clickIndex(num)])
            }
            if parts.count == 2, let x = Double(parts[0]), let y = Double(parts[1]), x.isFinite, y.isFinite, abs(x) <= 65_536, abs(y) <= 65_536 {
                return remember([.clickPoint(x: x, y: y)])
            }
            let target = cleanTargetNoun(rawTarget)
            if !target.isEmpty { return remember([.clickLabel(target)]) }
        }
        if stripped.lowercased().hasPrefix("run shortcut ") {
            let name = String(stripped.dropFirst(13)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return remember([.shortcut(name, input: nil)]) }
        }

        // 11. Direct DSL grammar after politeness stripping.
        // Guard against natural-language conversational directives like "reply to <name> saying ..."
        // colliding with the DSL `say`/`reply` synonym; only accept explicitly quoted `say`/`speak` at T0.
        if let direct = ActionCommand.parse(line: stripped) {
            if case .say = direct {
                let low = stripped.lowercased()
                let isExplicitQuoted = low.hasPrefix("say \"") || low.hasPrefix("speak \"")
                if !isExplicitQuoted {
                    return nil
                }
            }
            return remember([direct])
        }

        return nil
    }

    public func stripPoliteness(_ s: String) -> String {
        var out = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = [
            #"^(?:hey|hay|hi|ok|okay)[,\s]+glide(?:\s*well|w\w{0,3})?[,.\s]+"#,
            #"^(?:um|uh|er|ah|like|so|well|actually)[,\s]+"#,
            #"^(?:can|could|would|will)\s+you\s+(?:please\s+)?"#,
            #"^please\s+"#,
            #"^go\s+ahead\s+and\s+"#,
            #"^just\s+"#,
            #"^i\s+want\s+you\s+to\s+"#,
            #"^(?:um|uh|er|ah)[,\s]+"#,
        ]
        for pattern in prefixes {
            out = out.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        out = out.replacingOccurrences(of: #"[?!.。！？]+$"#, with: "", options: .regularExpression)
        out = out.replacingOccurrences(of: #"\s+please$"#, with: "", options: [.regularExpression, .caseInsensitive])
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func cleanTargetNoun(_ s: String) -> String {
        var out = s.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "\"'")))
        out = out.replacingOccurrences(of: #"^(?:the|a|an)\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
        out = out.replacingOccurrences(of: #"\s+(?:button|icon|link|tab|field|menu|item|checkbox|toggle)$"#, with: "", options: [.regularExpression, .caseInsensitive])
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func parseNaturalTile(_ lower: String, original: String) -> ActionCommand? {
        let layoutAliases: [(String, WindowTile)] = [
            ("top left", .topLeft), ("upper left", .topLeft),
            ("top right", .topRight), ("upper right", .topRight),
            ("bottom left", .bottomLeft), ("lower left", .bottomLeft),
            ("bottom right", .bottomRight), ("lower right", .bottomRight),
            ("left two thirds", .leftTwoThirds), ("right two thirds", .rightTwoThirds),
            ("left third", .leftThird), ("center third", .centerThird), ("right third", .rightThird),
            ("left half", .left), ("right half", .right), ("top half", .top), ("bottom half", .bottom),
            ("almost maximize", .almostMaximize), ("maximize", .maximize), ("full screen", .maximize),
            ("next display", .nextDisplay), ("other monitor", .nextDisplay), ("other screen", .nextDisplay),
            ("center window", .center), ("center", .center),
            ("tile left", .left), ("tile right", .right), ("snap left", .left), ("snap right", .right),
            ("move left", .left), ("move right", .right),
        ]

        for (phrase, layout) in layoutAliases {
            if lower == phrase {
                return .tile(app: nil, layout: layout)
            }
            if lower.contains(" on the \(phrase)") || lower.contains(" in the \(phrase)") || lower.contains(" to the \(phrase)") {
                let prefix = original.replacingOccurrences(of: #"(?i)^(?:put|move|snap|tile)\s+"#, with: "", options: .regularExpression)
                if let range = prefix.range(of: #"(?i)\s+(?:on|in|to)\s+the\s+"# + NSRegularExpression.escapedPattern(for: phrase), options: .regularExpression) {
                    let app = String(prefix[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                    return .tile(app: app.isEmpty || app.lowercased() == "this" || app.lowercased() == "it" || app.lowercased() == "window" ? nil : app, layout: layout)
                }
            }
        }
        return nil
    }

    private func matchesAny(_ s: String, _ phrases: [String]) -> Bool {
        phrases.contains { s == $0 || s.hasPrefix($0 + " ") }
    }

    private func remember(_ cmds: [ActionCommand]) -> [ActionCommand] {
        if let last = cmds.last { lastCommand = last }
        return cmds
    }
}
