import Foundation

public enum DelegationMode: String, Codable, Sendable, CaseIterable {
    /// Explains, points, and draws annotations only. Never sends input.
    case guide
    /// Plans and previews every proposed action; user clicks Allow Once or Cancel.
    case review
    /// Auto-runs safe read/scroll/navigation/open commands; confirms clicks/typing/risky actions.
    case assist
    /// Acts inside the target app via AX/PID-targeted events without hijacking cursor.
    case background
    /// Full pointer/keyboard control with deterministic safety gate for risky actions.
    case drive
    /// Computes actions and OS events without injecting input.
    case dryRun = "dry-run"

    public var displayName: String {
        switch self {
        case .guide: return "Guide"
        case .review: return "Review"
        case .assist: return "Assist"
        case .background: return "Background"
        case .drive: return "Drive"
        case .dryRun: return "Dry Run"
        }
    }

    public var shortDescription: String {
        switch self {
        case .guide: return "Draw & explain only, never click"
        case .review: return "Preview and approve each input"
        case .assist: return "Auto-scroll & open; confirm clicks/typing"
        case .background: return "Act inside app without moving cursor"
        case .drive: return "Full control with risky-action gate"
        case .dryRun: return "Simulate without injecting input"
        }
    }

    public var allowsInputInjection: Bool {
        switch self {
        case .guide, .dryRun: return false
        case .review, .assist, .background, .drive: return true
        }
    }
}

public enum EscalationTier: Int, Codable, Sendable, Comparable {
    case localGrammar = 0
    case accessibility = 1
    case macOSBridge = 2
    case visionOCR = 3
    case textPlanner = 4
    case roiVision = 5

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let raw = try c.decode(Int.self)
        // Map legacy serialized tier 6 (unimplemented liveMultimodal) to roiVision for backward compatibility.
        if let tier = EscalationTier(rawValue: raw) {
            self = tier
        } else if raw >= 6 {
            self = .roiVision
        } else {
            self = .localGrammar
        }
    }

    public static func < (lhs: EscalationTier, rhs: EscalationTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var label: String {
        switch self {
        case .localGrammar: return "T0 Grammar"
        case .accessibility: return "T1 Accessibility"
        case .macOSBridge: return "T2 macOS/Raycast"
        case .visionOCR: return "T3 Vision OCR"
        case .textPlanner: return "T4 Text DSL"
        case .roiVision: return "T5 ROI Vision"
        }
    }
}
