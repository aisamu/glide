import Foundation

public struct PracticeNoteState: Codable, Sendable {
    public var title: String
    public var body: String
    public var starred: Bool
    public var color: String
    public var colors: [String]

    public static let initial = PracticeNoteState(
        title: "Sunday ideas",
        body: "Walk by the river, bake sourdough, test Glide.",
        starred: false,
        color: "peach",
        colors: ["peach", "blue", "mint", "amber", "lavender"]
    )
}

/// Built-in zero-permission sandbox (inspired by OpenSkydive) for testing & benchmarking without OS access.
public actor PracticeSandbox {
    private var state: PracticeNoteState = .initial

    public init() {}

    public func currentState() -> PracticeNoteState { state }

    public func reset() -> PracticeNoteState {
        state = .initial
        return state
    }

    public func snapshot() -> ScreenSnapshot {
        let elements: [ScreenElement] = [
            ScreenElement(index: 1, role: "AXTextField", label: "Title", value: state.title, frame: ScreenRect(x: 40, y: 40, width: 320, height: 32), source: .practice),
            ScreenElement(index: 2, role: "AXButton", label: "Star", value: state.starred ? "on" : "off", frame: ScreenRect(x: 380, y: 40, width: 72, height: 32), source: .practice),
            ScreenElement(index: 3, role: "AXButton", label: "Color", value: state.color, frame: ScreenRect(x: 462, y: 40, width: 80, height: 32), source: .practice),
            ScreenElement(index: 4, role: "AXTextArea", label: "Note body", value: state.body, frame: ScreenRect(x: 40, y: 88, width: 502, height: 140), source: .practice),
            ScreenElement(index: 5, role: "AXButton", label: "Reset", frame: ScreenRect(x: 40, y: 244, width: 76, height: 30), source: .practice),
            ScreenElement(index: 6, role: "AXButton", label: "Save", frame: ScreenRect(x: 466, y: 244, width: 76, height: 30), source: .practice),
        ]
        return ScreenSnapshot(
            appName: "Glide Practice",
            bundleIdentifier: "dev.glide.practice",
            pid: 0,
            windowTitle: "\(state.title) (\(state.color)\(state.starred ? ", ★" : ""))",
            displayBounds: ScreenRect(x: 0, y: 0, width: 580, height: 300),
            scaleFactor: 2.0,
            elements: elements,
            usedOCR: false,
            isPractice: true
        )
    }

    public func apply(_ command: ActionCommand) -> String {
        switch command {
        case .clickIndex(let idx, _):
            switch idx {
            case 2:
                state.starred.toggle()
                return state.starred ? "Starred the note." : "Unstarred the note."
            case 3:
                if let i = state.colors.firstIndex(of: state.color) {
                    state.color = state.colors[(i + 1) % state.colors.count]
                }
                return "Changed note color to \(state.color)."
            case 5:
                state = .initial
                return "Reset the practice note."
            case 6:
                return "Saved practice note '\(state.title)'."
            default:
                return "Clicked control #\(idx)."
            }
        case .clickLabel(let label):
            let l = AccessibilityReader.normalizeLabel(label)
            if l.contains("star") { return apply(.clickIndex(2)) }
            if l.contains("color") { return apply(.clickIndex(3)) }
            if l.contains("reset") { return apply(.clickIndex(5)) }
            if l.contains("save") { return apply(.clickIndex(6)) }
            return "No matching practice control '\(label)'."
        case .type(let text):
            state.title = text
            return "Renamed note to '\(text)'."
        case .guide(_, let target, _):
            return "Highlighted '\(target)' on the practice note."
        case .say(let msg), .done(let msg):
            return msg.isEmpty ? "Done." : msg
        default:
            return "Simulated \(command.dslLine) in Practice."
        }
    }
}
