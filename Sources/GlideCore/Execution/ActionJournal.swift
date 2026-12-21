import AppKit
import Foundation

/// Tracks reversible side effects executed during a task so the user can say
/// `"undo all of that"` / `"rewind that"` / `glide undo` to cleanly unwind the last task.
/// Adapted from Benson's `ActionJournal` (MIT).
@MainActor
public final class ActionJournal {
    public static let shared = ActionJournal()

    public enum ReversibleEntry: Sendable, Equatable {
        case switchedFromApp(bundleID: String, appName: String)
        case openedURL(url: String)
        case typedText(charCount: Int, bundleID: String? = nil)
        case replacedSelection(charCount: Int, bundleID: String? = nil)
        case modifiedClipboard(previousText: String?)
    }

    public struct TaskSnapshot: Sendable, Equatable {
        public let command: String
        public let entries: [ReversibleEntry]
        public let finishedAt: Date

        public init(command: String, entries: [ReversibleEntry], finishedAt: Date = Date()) {
            self.command = command
            self.entries = entries
            self.finishedAt = finishedAt
        }
    }

    private var currentCommand: String?
    private var currentEntries: [ReversibleEntry] = []
    public private(set) var lastCompletedTask: TaskSnapshot?

    public init() {}

    public var canUndoLastTask: Bool {
        lastCompletedTask != nil
    }

    public func beginTask(command: String, priorFrontmostBundleID: String?, priorFrontmostName: String?) {
        currentCommand = command
        currentEntries = []
        if let bid = priorFrontmostBundleID, !bid.isEmpty,
           !PrivacyPolicy.isSystemSecurityOrSelf(appName: priorFrontmostName ?? "", bundleID: bid) {
            currentEntries.append(.switchedFromApp(bundleID: bid, appName: priorFrontmostName ?? ""))
        }
    }

    public func record(_ entry: ReversibleEntry) {
        guard currentCommand != nil else { return }
        if case .switchedFromApp = entry,
           currentEntries.contains(where: { if case .switchedFromApp = $0 { return true }; return false }) {
            return
        }
        currentEntries.append(entry)
    }

    @discardableResult
    public func finishTask() -> String? {
        defer {
            currentCommand = nil
            currentEntries = []
        }
        guard let cmd = currentCommand else { return nil }
        let hasMutating = currentEntries.contains { entry in
            switch entry {
            case .switchedFromApp: return false
            default: return true
            }
        }
        guard hasMutating else { return nil }
        let snap = TaskSnapshot(command: cmd, entries: currentEntries, finishedAt: Date())
        lastCompletedTask = snap
        return Self.summarize(entries: snap.entries)
    }

    public func clear() {
        currentCommand = nil
        currentEntries = []
        lastCompletedTask = nil
    }

    /// Detects natural voice/text rewind phrases ("undo all of that", "rewind that", "undo last task").
    public nonisolated static func isRewindCommand(_ raw: String) -> Bool {
        let trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,;:"))
        let low = raw.lowercased().trimmingCharacters(in: trimChars)
        let phrases: Set<String> = [
            "undo all of that",
            "undo that",
            "undo last task",
            "undo last action",
            "rewind that",
            "rewind last task",
            "revert that",
        ]
        return phrases.contains(low)
    }

    public nonisolated static func summarize(entries: [ReversibleEntry]) -> String {
        var parts: [String] = []
        let urls = entries.filter { if case .openedURL = $0 { return true }; return false }.count
        let typed = entries.reduce(0) { acc, e in
            switch e {
            case .typedText(let n, _), .replacedSelection(let n, _): return acc + n
            default: return acc
            }
        }
        let clipChanged = entries.contains { if case .modifiedClipboard = $0 { return true }; return false }
        if urls > 0 { parts.append("\(urls) tab\(urls == 1 ? "" : "s")") }
        if typed > 0 { parts.append("typed text") }
        if clipChanged { parts.append("clipboard") }
        return parts.isEmpty ? "last action" : parts.joined(separator: ", ")
    }

    /// Pure planner returning ordered rewind actions (reverse chronological) for unit testing & execution.
    public nonisolated static func rewindPlan(for entries: [ReversibleEntry]) -> [String] {
        var steps: [String] = []
        var priorAppToRestore: String? = nil
        var restoredClipboard = false

        for entry in entries.reversed() {
            switch entry {
            case .openedURL(let url):
                steps.append("close_tab:\(url)")
            case .typedText, .replacedSelection:
                steps.append("cmd_z")
            case .modifiedClipboard(let prev):
                if !restoredClipboard {
                    restoredClipboard = true
                    steps.append("restore_clipboard:\(prev ?? "")")
                }
            case .switchedFromApp(let bundleID, _):
                priorAppToRestore = bundleID
            }
        }
        if let bid = priorAppToRestore {
            steps.append("activate_app:\(bid)")
        }
        return steps
    }

    /// Executes reverse-chronological rewind for the last completed task.
    public func rewindLastTask() async -> String {
        guard let snap = lastCompletedTask else {
            return "Nothing recent to undo."
        }
        lastCompletedTask = nil

        var undoneParts: [String] = []
        var priorBundleToRestore: String? = nil
        var restoredClipboard = false

        for entry in snap.entries.reversed() {
            switch entry {
            case .openedURL:
                // Close active browser tab cleanly if a browser is frontmost.
                if let front = NSWorkspace.shared.frontmostApplication,
                   let name = front.localizedName?.lowercased(),
                   ["safari", "google chrome", "brave browser", "arc", "firefox", "microsoft edge", "orion", "vivaldi", "opera", "zen"].contains(name) {
                    _ = await InputExecutor.execute(.press("cmd+w"), mode: .drive, snapshot: nil)
                    try? await Task.sleep(for: .milliseconds(60))
                    undoneParts.append("closed tab")
                }
            case .typedText(_, let bundleID), .replacedSelection(_, let bundleID):
                if let bid = bundleID, !bid.isEmpty {
                    guard !PrivacyPolicy.isSystemSecurityOrSelf(bundleID: bid) else { continue }
                    if NSWorkspace.shared.frontmostApplication?.bundleIdentifier != bid {
                        guard let targetApp = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first else {
                            continue
                        }
                        _ = targetApp.activate(options: [])
                        try? await Task.sleep(for: .milliseconds(80))
                    }
                }
                _ = await InputExecutor.execute(.press("cmd+z"), mode: .drive, snapshot: nil)
                try? await Task.sleep(for: .milliseconds(60))
                undoneParts.append("reverted typing")
            case .modifiedClipboard(let previous):
                if !restoredClipboard {
                    restoredClipboard = true
                    if let previous {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(previous, forType: .string)
                        undoneParts.append("restored clipboard")
                    }
                }
            case .switchedFromApp(let bundleID, _):
                priorBundleToRestore = bundleID
            }
        }

        if let bid = priorBundleToRestore,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first {
            _ = app.activate(options: [])
            undoneParts.append("restored \(app.localizedName ?? "previous app")")
        }

        if undoneParts.isEmpty {
            return "Rewound previous step."
        }
        var seen = Set<String>()
        let unique = undoneParts.filter { seen.insert($0).inserted }
        return "Undid: " + unique.joined(separator: ", ") + "."
    }
}
