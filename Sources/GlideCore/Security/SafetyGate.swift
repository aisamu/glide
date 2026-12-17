import Foundation

public enum SafetyDecision: Sendable, Equatable {
    case allow
    case confirm(reason: String, riskLevel: RiskLevel)
    case deny(reason: String)
}

public enum RiskLevel: String, Codable, Sendable {
    case low, medium, high, critical
}

/// Deterministic local policy running strictly outside the model.
public actor SafetyGate {
    private var consecutiveDenials = 0
    private var lastBatchKey: String?
    private var repeatedBatchCount = 0
    private var selfOverlayFrames: [ScreenRect] = []

    private static let riskyLabelWords: [String] = [
        "send", "submit", "delete", "remove", "trash", "erase", "wipe",
        "pay", "purchase", "buy", "checkout", "confirm order", "transfer",
        "publish", "post", "tweet", "share", "upload", "approve", "merge",
        "sign out", "log out", "quit", "shut down", "restart", "empty trash",
        "unsubscribe", "revoke", "overwrite", "replace", "format",
    ]

    private static let destructiveShellPatterns: [String] = [
        #"\brm\s+-[^\s]*r"#,
        #"\bsudo\b"#,
        #"\bmkfs\b"#,
        #"\bdd\s+if="#,
        #"\bcurl\b.*\|\s*(?:sh|bash|zsh)"#,
        #"\bgit\s+push\s+.*--force"#,
        #"\bgit\s+reset\s+--hard"#,
        #"\bdrop\s+(?:table|database)\b"#,
        #"\btruncate\s+table\b"#,
        #"\bchmod\s+777\b"#,
    ]

    public init() {}

    public func updateOverlayFrames(_ frames: [ScreenRect]) {
        self.selfOverlayFrames = frames
    }

    public func recordDenial() -> Bool {
        consecutiveDenials += 1
        return consecutiveDenials >= 3
    }

    public func recordApproval() {
        consecutiveDenials = 0
    }

    public func resetTask() {
        consecutiveDenials = 0
        lastBatchKey = nil
        repeatedBatchCount = 0
    }

    /// Detects stalling loops (3rd identical batch on an unchanged screen).
    public func checkBatchStall(commands: [ActionCommand], frameHash: UInt64?) -> Bool {
        let key = commands.map(\.dslLine).joined(separator: ";") + "@\(frameHash ?? 0)"
        if key == lastBatchKey {
            repeatedBatchCount += 1
            return repeatedBatchCount >= 2
        }
        lastBatchKey = key
        repeatedBatchCount = 0
        return false
    }

    public func evaluate(
        command: ActionCommand,
        mode: DelegationMode,
        snapshot: ScreenSnapshot?
    ) -> SafetyDecision {
        // Non-input commands are always allowed.
        switch command {
        case .wait, .showNumbers, .hideNumbers, .guide, .say, .needVision, .ask, .done:
            return .allow
        default:
            break
        }

        // Guide and dry-run never inject input.
        if mode == .guide || mode == .dryRun {
            return .deny(reason: "Mode '\(mode.displayName)' does not allow OS input.")
        }

        // Practice sandbox is isolated and safe.
        if snapshot?.isPractice == true {
            return .allow
        }

        // Hard-block typing into password/secure fields.
        if case .type(let text) = command {
            if snapshot?.focusedIsSecure == true {
                return .deny(reason: "Refused to type into a password/secure field. Please enter it yourself.")
            }
            let lower = text.lowercased()
            for pattern in Self.destructiveShellPatterns {
                if lower.range(of: pattern, options: .regularExpression) != nil {
                    return .confirm(reason: "Typed text looks like a destructive shell command.", riskLevel: .critical)
                }
            }
        }

        // Reject clicks onto Glide's own overlay.
        if case .clickPoint(let x, let y, _, _) = command {
            if selfOverlayFrames.contains(where: { $0.contains(x: x, y: y) }) {
                return .deny(reason: "Rejected self-click on Glide overlay.")
            }
        }
        if case .clickIndex(let idx, _) = command, let el = snapshot?.element(atIndex: idx) {
            if selfOverlayFrames.contains(where: { $0.contains(x: el.frame.midX, y: el.frame.midY) }) {
                return .deny(reason: "Rejected self-click on Glide overlay.")
            }
            if el.isSecure {
                return .confirm(reason: "Clicking a password/secure field (\(el.label)).", riskLevel: .high)
            }
            if let hit = matchedRiskyWord(el.label) {
                return .confirm(reason: "Clicking \"\(el.label)\" matches sensitive action '\(hit)'.", riskLevel: .high)
            }
        }
        if case .clickLabel(let label) = command, let hit = matchedRiskyWord(label) {
            return .confirm(reason: "Clicking \"\(label)\" matches sensitive action '\(hit)'.", riskLevel: .high)
        }
        if case .menu(let path) = command, let last = path.last, let hit = matchedRiskyWord(last) {
            return .confirm(reason: "Menu item \"\(path.joined(separator: " > "))\" matches '\(hit)'.", riskLevel: .high)
        }

        // Risky keyboard shortcuts.
        if case .press(let chord) = command {
            let norm = chord.lowercased().replacingOccurrences(of: " ", with: "")
            let highRiskChords = ["cmd+q", "command+q", "cmd+backspace", "cmd+shift+backspace", "cmd+opt+esc"]
            if highRiskChords.contains(norm) {
                return .confirm(reason: "Shortcut \(chord) can quit or delete data.", riskLevel: .high)
            }
            let mediumRiskChords = ["cmd+w", "command+w", "cmd+return", "cmd+enter"]
            if mediumRiskChords.contains(norm) && mode != .drive {
                return .confirm(reason: "Shortcut \(chord) closes a window or sends a message.", riskLevel: .medium)
            }
        }

        // Review mode asks before every OS input.
        if mode == .review {
            return .confirm(reason: "Review mode: allow `\(command.dslLine)`?", riskLevel: .low)
        }

        // Assist mode auto-runs scroll, open, focus, tile, move; confirms clicks/typing/press/drag.
        if mode == .assist {
            switch command {
            case .scroll, .openApp, .openURL, .focusApp, .tile, .move, .raycast:
                return .allow
            default:
                return .confirm(reason: "Assist mode: confirm `\(command.dslLine)`?", riskLevel: .low)
            }
        }

        return .allow
    }

    private func matchedRiskyWord(_ label: String) -> String? {
        let lower = label.lowercased()
        for word in Self.riskyLabelWords {
            if lower == word || lower.contains(" \(word)") || lower.contains("\(word) ") || lower.hasPrefix(word) {
                return word
            }
        }
        return nil
    }
}
