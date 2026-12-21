import AppKit
import Foundation

/// Parsed zero-token local watcher request (e.g. `"tell me when this build finishes"`, `"click Join when it appears"`).
public struct LocalWatchSpec: Equatable, Sendable {
    public enum TriggerKind: Equatable, Sendable {
        /// Fires when the screen visually settles after changing (3 consecutive quiet polls after motion).
        case visuallyFinished
        /// Fires as soon as a specific keyword appears via local ANE Vision OCR.
        case ocrKeyword(String)
    }

    public let label: String
    public let trigger: TriggerKind
    public let followUpCommand: String?

    public init(label: String, trigger: TriggerKind, followUpCommand: String? = nil) {
        self.label = label
        self.trigger = trigger
        self.followUpCommand = followUpCommand
    }
}

/// Zero-Token Local Screen Watcher:
/// - Polls every 1.5s using Glide's `ScreenCapturer` + `FrameDiffer` dHash or local ANE `VisionOCR` ($0 while waiting).
/// - Respects `PrivacyPolicy` & `excludedBundleIDs` on every poll.
/// - Auto-expires safely after 30 minutes or on `"cancel watchers"` / `"stop watching"`.
/// - Dispatches follow-up commands back through `EscalationEngine` (full `SafetyGate` enforcement).
/// Adapted from Benson's `LocalWatcherManager` (MIT).
@MainActor
public final class LocalWatcherManager {
    public static let shared = LocalWatcherManager()

    private var activeTask: Task<Void, Never>?
    public private(set) var activeSpec: LocalWatchSpec?
    public private(set) var armedAppName: String?

    public var isWatching: Bool { activeTask != nil }
    public var activeSummary: String? { activeSpec.map { "Watching: \($0.label)" } }

    public var onStatusChange: (@MainActor (String?) -> Void)?

    public init() {}

    // MARK: - Pure Voice/Text Command Parsers

    public nonisolated static func isCancelWatchersCommand(_ raw: String) -> Bool {
        let trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,;:"))
        let low = raw.lowercased().trimmingCharacters(in: trimChars)
        let phrases: Set<String> = [
            "cancel watchers", "cancel watcher", "cancel all watchers",
            "stop watching", "stop watcher", "stop all watchers",
            "clear watchers", "cancel alert", "cancel screen watcher",
        ]
        return phrases.contains(low)
    }

    public nonisolated static func parseWatchCommand(_ raw: String) -> LocalWatchSpec? {
        let trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,;:"))
        let cleaned = raw.trimmingCharacters(in: trimChars)
        let low = cleaned.lowercased()
        guard !low.isEmpty else { return nil }

        let alertPrefixes = [
            "tell me when ", "alert me when ", "notify me when ",
            "let me know when ", "ping me when ", "watch until ",
        ]
        for prefix in alertPrefixes where low.hasPrefix(prefix) {
            let cond = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: trimChars)
            guard !cond.isEmpty else { continue }
            let condLow = cond.lowercased()
            if condLow.contains("finish") || condLow.contains("done") || condLow.contains("complete")
                || condLow.contains("build") || condLow.contains("download") || condLow.contains("export") {
                return LocalWatchSpec(label: cond, trigger: .visuallyFinished, followUpCommand: nil)
            }
            if let quoted = extractQuotedOrKeyword(from: cond) {
                return LocalWatchSpec(label: cond, trigger: .ocrKeyword(quoted), followUpCommand: nil)
            }
            return LocalWatchSpec(label: cond, trigger: .visuallyFinished, followUpCommand: nil)
        }

        if let whenRange = low.range(of: " when ") {
            let actionPart = String(cleaned[..<whenRange.lowerBound]).trimmingCharacters(in: trimChars)
            let condPart = String(cleaned[whenRange.upperBound...]).trimmingCharacters(in: trimChars)
            let actionLow = actionPart.lowercased()
            if (actionLow.hasPrefix("click ") || actionLow.hasPrefix("press ") || actionLow.hasPrefix("open ")),
               !condPart.isEmpty {
                let targetWord: String
                if actionLow.hasPrefix("click ") {
                    targetWord = String(actionPart.dropFirst(6)).trimmingCharacters(in: trimChars)
                } else {
                    targetWord = extractQuotedOrKeyword(from: condPart) ?? condPart
                }
                if !targetWord.isEmpty && targetWord.split(separator: " ").count <= 3 {
                    return LocalWatchSpec(
                        label: "\(actionPart) when \(condPart)",
                        trigger: .ocrKeyword(targetWord),
                        followUpCommand: actionPart
                    )
                }
            }
        }
        return nil
    }

    private nonisolated static func extractQuotedOrKeyword(from cond: String) -> String? {
        for quote in ["\"", "'"] {
            let parts = cond.components(separatedBy: quote)
            if parts.count >= 3 {
                let inner = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !inner.isEmpty { return inner }
            }
        }
        let low = cond.lowercased()
        for cue in ["says ", "shows ", "appears "] {
            if let r = low.range(of: cue) {
                let tail = String(cond[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty && tail.split(separator: " ").count <= 4 {
                    return tail
                }
            }
        }
        return nil
    }

    // MARK: - Watcher Lifecycle

    public func startWatcher(
        _ spec: LocalWatchSpec,
        config: GlideConfig,
        onAlert: @escaping @MainActor (String) -> Void,
        onTriggeredCommand: @escaping @MainActor (String) -> Void
    ) {
        cancelAll()
        activeSpec = spec
        armedAppName = NSWorkspace.shared.frontmostApplication?.localizedName
        onStatusChange?(activeSummary)

        let maxDurationSeconds: TimeInterval = 30 * 60
        let excludedBundleIDs = config.excludedBundleIDs

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let startedAt = Date()
            var lastHash: UInt64 = 0
            var sawMovement = false
            var stableCount = 0

            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled else { return }

                if Date().timeIntervalSince(startedAt) >= maxDurationSeconds {
                    self.activeTask = nil
                    self.activeSpec = nil
                    self.armedAppName = nil
                    self.onStatusChange?(nil)
                    onAlert("Watcher expired after 30 minutes (\(spec.label)).")
                    return
                }

                // Skip polling while a privacy-protected app is frontmost.
                if let front = NSWorkspace.shared.frontmostApplication,
                   PrivacyPolicy.isPrivacyProtected(
                       appName: front.localizedName ?? "",
                       bundleID: front.bundleIdentifier,
                       excludedBundleIDs: excludedBundleIDs
                   ) {
                    continue
                }

                guard let captured = try? await ScreenCapturer.captureActiveDisplay(excludedBundleIDs: excludedBundleIDs) else {
                    continue
                }

                switch spec.trigger {
                case .ocrKeyword(let keyword):
                    let cursor = CGEvent(source: nil)?.location
                    if let _ = try? await VisionOCR.findText(
                        keyword,
                        in: captured.image,
                        displayBounds: captured.displayBounds,
                        privacyShieldEnabled: true,
                        nearPoint: cursor,
                        fast: true
                    ) {
                        self.fire(spec: spec, onAlert: onAlert, onTriggeredCommand: onTriggeredCommand)
                        return
                    }

                case .visuallyFinished:
                    let diff = FrameDiffer.analyze(image: captured.image, previousHash: lastHash == 0 ? nil : lastHash, previousTiles: nil)
                    let currentHash = diff.dHash
                    if lastHash == 0 {
                        lastHash = currentHash
                        continue
                    }
                    let dist = (lastHash ^ currentHash).nonzeroBitCount
                    if dist > 3 {
                        sawMovement = true
                        stableCount = 0
                        lastHash = currentHash
                    } else if sawMovement {
                        stableCount += 1
                        if stableCount >= 3 {
                            self.fire(spec: spec, onAlert: onAlert, onTriggeredCommand: onTriggeredCommand)
                            return
                        }
                    }
                }
            }
        }
    }

    public func cancelAll() {
        activeTask?.cancel()
        activeTask = nil
        activeSpec = nil
        armedAppName = nil
        onStatusChange?(nil)
    }

    private func fire(
        spec: LocalWatchSpec,
        onAlert: @escaping @MainActor (String) -> Void,
        onTriggeredCommand: @escaping @MainActor (String) -> Void
    ) {
        let appSuffix = armedAppName.map { " (\($0))" } ?? ""
        activeTask = nil
        activeSpec = nil
        armedAppName = nil
        onStatusChange?(nil)

        if let followUp = spec.followUpCommand, !followUp.isEmpty {
            onAlert("Watcher triggered: running '\(followUp)'.")
            onTriggeredCommand(followUp)
        } else {
            onAlert("Ready: \(spec.label)\(appSuffix)")
        }
    }
}
