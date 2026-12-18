import Foundation

public enum DictationAction: Sendable, Equatable {
    case type(String)
    case erase(count: Int)
    case undo
    case insertLastAnswer
    case none
}

/// Cleans and optionally polishes dictated speech (`verbatim`, `clean`, `polish`).
public enum DictationEngine {
    public static let defaultPolishTimeoutMs = 1200

    private static let noiseTagRegex = try? NSRegularExpression(
        pattern: #"\[[^\]]*\]|\((?:[a-z]+ ?){1,3}\)|\*[^*\n]{1,30}\*|[♪♫]+"#
    )

    private static let fillers: Set<String> = [
        "um", "umm", "ummm", "uh", "uhh", "uhm", "er", "erm", "ah", "ahh", "hmm", "hm", "mm", "mmm", "eh", "ehm",
    ]

    private static let intentionalDoubles: Set<String> = [
        "very", "really", "so", "no", "yes", "bye", "ha", "haha", "now", "there", "that", "had", "is",
        "long", "far", "more", "many", "go", "come", "knock", "wait",
    ]

    private static let correctionMarkers: [[String]] = [
        ["sorry", "i", "mean"],
        ["no", "i", "mean"],
        ["no", "wait"],
        ["no", "sorry"],
        ["or", "rather"],
        ["scratch", "that"],
    ]

    private static let spokenPunctuation: [([String], String)] = [
        (["exclamation", "mark"], "!"),
        (["exclamation", "point"], "!"),
        (["question", "mark"], "?"),
        (["full", "stop"], "."),
        (["new", "paragraph"], "\n\n"),
        (["new", "line"], "\n"),
        (["open", "quote"], "\""),
        (["close", "quote"], "\""),
        (["end", "quote"], "\""),
        (["unquote"], "\""),
        (["comma"], ","),
        (["period"], "."),
        (["colon"], ":"),
        (["semicolon"], ";"),
    ]

    private static let guardedPunctWords: Set<String> = ["comma", "period", "colon"]
    private static let articles: Set<String> = [
        "the", "a", "an", "this", "that", "my", "your", "his", "her", "its", "our", "their", "one", "each", "every",
    ]

    private static let erasePhrases: Set<String> = [
        "delete that", "delete this", "delete it", "scratch that", "strike that",
    ]
    private static let undoPhrases: Set<String> = [
        "undo", "undo that", "undo it",
    ]

    public static func bare(_ token: String) -> String {
        SafetyGate.fold(token.replacingOccurrences(of: "’", with: "'"))
            .trimmingCharacters(in: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'")).inverted)
    }

    /// Deterministic fast (<5 ms) cleanup: strips noise tags, fillers, accidental stutters,
    /// simple self-corrections, and converts spoken punctuation.
    public static func clean(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        if let re = noiseTagRegex {
            text = re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: " ")
        }

        let rawTokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !rawTokens.isEmpty else { return "" }

        // 1. Strip fillers & accidental stutters (keeping intentional doubles).
        var filtered: [String] = []
        filtered.reserveCapacity(rawTokens.count)
        for tok in rawTokens {
            let b = bare(tok)
            if !b.isEmpty && fillers.contains(b) { continue }
            if let prev = filtered.last {
                let pb = bare(prev)
                if !b.isEmpty && b == pb && !intentionalDoubles.contains(b) && !prev.hasSuffix(".") && !prev.hasSuffix(",") {
                    continue
                }
            }
            filtered.append(tok)
        }

        // 2. Apply self-correction markers ("meet at three no wait four" -> "meet at four").
        let filteredBare = filtered.map(bare)
        var corrected: [String] = []
        var correctedBare: [String] = []
        var i = 0
        while i < filtered.count {
            var matchedMarkerLen = 0
            for marker in correctionMarkers {
                if i + marker.count <= filtered.count && Array(filteredBare[i..<(i + marker.count)]) == marker {
                    matchedMarkerLen = marker.count
                    break
                }
            }
            if matchedMarkerLen > 0 && !corrected.isEmpty && i + matchedMarkerLen < filtered.count {
                // Drop the immediately preceding token that is being corrected.
                corrected.removeLast()
                correctedBare.removeLast()
                i += matchedMarkerLen
            } else {
                corrected.append(filtered[i])
                correctedBare.append(filteredBare[i])
                i += 1
            }
        }

        // 3. Replace spoken punctuation / layout phrases.
        var out = ""
        var capitalizeNext = false
        i = 0
        while i < corrected.count {
            var matchedPunct: (len: Int, mark: String)?
            for (phrase, mark) in spokenPunctuation {
                guard i + phrase.count <= corrected.count else { continue }
                guard Array(correctedBare[i..<(i + phrase.count)]) == phrase else { continue }
                if phrase.count == 1, guardedPunctWords.contains(phrase[0]), i > 0, articles.contains(correctedBare[i - 1]) {
                    continue
                }
                matchedPunct = (phrase.count, mark)
                break
            }

            if let mp = matchedPunct {
                if mp.mark == "\n" || mp.mark == "\n\n" {
                    out = out.trimmingCharacters(in: CharacterSet(charactersIn: " "))
                    out += mp.mark
                    capitalizeNext = true
                } else {
                    out = out.trimmingCharacters(in: CharacterSet(charactersIn: " "))
                    // Avoid duplicate punctuation when ASR already inserted a comma/period before the spoken word ("hello, comma").
                    while let last = out.last,
                          (last == mp.mark.first || (",;:".contains(last) && ",;:.!?".contains(mp.mark.first!))) {
                        out.removeLast()
                    }
                    out += mp.mark
                    if mp.mark == "." || mp.mark == "!" || mp.mark == "?" {
                        capitalizeNext = true
                    }
                }
                i += mp.len
                continue
            }

            var word = corrected[i]
            if capitalizeNext, let first = word.first, first.isLowercase {
                word = first.uppercased() + word.dropFirst()
                capitalizeNext = false
            }
            if !out.isEmpty && !out.hasSuffix(" ") && !out.hasSuffix("\n") {
                out += " "
            }
            out += word
            if word.hasSuffix(".") || word.hasSuffix("!") || word.hasSuffix("?") {
                capitalizeNext = true
            }
            i += 1
        }

        return out.trimmingCharacters(in: .whitespaces)
    }

    /// Runs a fast grammar-only rewrite via `provider` within `timeoutMs`; falls back to `cleaned` on error/timeout/drift.
    public static func polish(
        _ cleaned: String,
        provider: (any ModelProvider)?,
        timeoutMs: Int = defaultPolishTimeoutMs
    ) async -> String {
        guard !cleaned.isEmpty, let provider else { return cleaned }
        let req = ModelRequest(
            systemPrompt: "Fix only grammar, punctuation, and capitalization of the user's dictated text. Keep the exact meaning, language, and wording. Output ONLY the corrected text with no quotes or commentary.",
            userPrompt: cleaned,
            maxTokens: min(400, max(64, cleaned.count / 2 + 40)),
            temperature: 0.0
        )

        let rewritten: String? = await withTaskGroup(of: String?.self) { group in
            group.addTask {
                guard let resp = try? await provider.complete(req) else { return nil }
                return resp.text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(timeoutMs))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }

        guard let candidate = rewritten, !candidate.isEmpty else { return cleaned }
        let ratio = Double(candidate.count) / Double(max(1, cleaned.count))
        guard ratio >= 0.5 && ratio <= 1.5 else { return cleaned }
        return candidate
    }

    public static func process(
        _ raw: String,
        style: DictationStyle,
        provider: (any ModelProvider)? = nil,
        timeoutMs: Int = defaultPolishTimeoutMs
    ) async -> String {
        switch style {
        case .verbatim:
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        case .clean:
            return clean(raw)
        case .polish:
            let cleaned = clean(raw)
            return await polish(cleaned, provider: provider, timeoutMs: timeoutMs)
        }
    }

    static func editCommand(for raw: String) -> DictationAction? {
        let norm = SafetyGate.fold(raw)
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .joined(separator: " ")
        if erasePhrases.contains(norm) { return .erase(count: 0) }
        if undoPhrases.contains(norm) { return .undo }
        return nil
    }
}

/// Tracks typed chunk lengths within a dictation session so `"delete that"` removes the previous part.
@MainActor
public final class DictationSession {
    private static let maxHistory = 50
    private var typedCounts: [Int] = []

    public init() {}

    public func reset() {
        typedCounts.removeAll()
    }

    public func handle(
        _ raw: String,
        style: DictationStyle,
        provider: (any ModelProvider)? = nil
    ) async -> DictationAction {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .none }

        if SpeechAddressFilter.isInsertAnswer(trimmed) {
            return .insertLastAnswer
        }
        if let edit = DictationEngine.editCommand(for: trimmed) {
            switch edit {
            case .erase:
                guard let count = typedCounts.popLast(), count > 0 else { return .none }
                return .erase(count: count)
            case .undo:
                return .undo
            default:
                break
            }
        }

        let processed = await DictationEngine.process(trimmed, style: style, provider: provider)
        guard !processed.isEmpty else { return .none }

        let toType = typedCounts.isEmpty || processed.hasPrefix("\n") || ",.;:!?".contains(processed.first!)
            ? processed
            : " " + processed
        typedCounts.append(toType.count)
        if typedCounts.count > Self.maxHistory {
            typedCounts.removeFirst(typedCounts.count - Self.maxHistory)
        }
        return .type(toType)
    }
}

/// Fast (<1 ms) deterministic filter checking whether speech in agent mode is directed at Glide,
/// whether a partial looks complete enough for early-start, and `"insert that"` phrases.
public enum SpeechAddressFilter {
    private static let names: Set<String> = ["glide", "glides"]
    private static let lead: Set<String> = ["please", "ok", "okay", "so", "and", "now", "then", "hey", "also", "just", "glide"]
    private static let verbs: Set<String> = [
        "open", "close", "go", "show", "find", "search", "look", "play", "pause", "stop", "type", "write",
        "send", "click", "scroll", "make", "create", "check", "tell", "read", "start", "run", "set", "turn",
        "take", "put", "move", "add", "delete", "remove", "copy", "paste", "save", "book", "order", "switch",
        "use", "download", "upload", "print", "mute", "unmute", "zoom", "reply", "forward", "answer", "call",
        "text", "email", "message", "translate", "summarize", "summarise", "explain", "list", "count", "compare",
        "fix", "change", "rename", "install", "update", "refresh", "reload", "select", "press", "hit", "drag",
        "fill", "sign", "log", "buy", "cancel", "undo", "redo", "minimize", "maximize", "navigate", "visit",
        "google", "browse", "watch", "listen", "record", "share", "post", "publish", "schedule", "remind",
        "note", "plan", "draft", "compose", "attach", "tile", "focus", "hide", "circle", "highlight",
    ]
    private static let asks: [String] = [
        "can you", "could you", "would you", "will you", "i want", "i need", "i d like", "i would like",
        "id like", "let s", "lets", "let me", "show me", "tell me", "give me", "help me", "find me",
        "get me", "how do i", "how can i", "i m looking for",
    ]
    private static let questions: Set<String> = [
        "what", "whats", "how", "hows", "where", "wheres", "when", "who", "whos", "why", "which",
        "is", "are", "do", "does", "did", "can", "could", "should", "will", "would",
    ]
    private static let screen: Set<String> = [
        "page", "button", "screen", "window", "file", "files", "tab", "tabs", "site", "website", "link",
        "email", "emails", "mail", "inbox", "message", "messages", "document", "doc", "folder", "app",
        "browser", "chrome", "safari", "terminal", "desktop", "cursor", "mouse", "keyboard", "volume",
        "sound", "wifi", "bluetooth", "calendar", "spreadsheet", "sheet", "video", "youtube", "music",
        "song", "playlist", "settings", "menu", "icon", "text", "field", "form", "password", "download", "pdf",
        "raycast", "numbers", "shortcut",
    ]
    private static let person: Set<String> = [
        "i", "im", "me", "my", "mine", "myself", "you", "your", "yours", "youre", "we", "our", "us",
    ]
    private static let filler: Set<String> = [
        "haha", "hahaha", "hehe", "lol", "hmm", "hm", "mm", "mmm", "mhm", "uh", "um", "uhm", "er", "erm", "ah", "oh", "ooh", "wow", "aha", "huh",
    ]
    private static let chat: [String] = [
        "hello ?", "hi mom", "hi dad", "hey mom", "hey dad", "how are you", "how s it going", "hows it going",
        "what s up", "whats up", "talk to you later", "talk soon", "see you", "see ya", "bye", "goodbye",
        "good night", "love you", "miss you", "call you back", "call you later", "on my way", "be there in",
        "thank you", "thanks", "you re welcome", "no problem",
    ]
    private static let narration: Set<String> = [
        "said", "says", "told", "tells", "was", "were", "went", "goes", "has", "had", "have",
        "wants", "wanted", "thinks", "thought", "knows", "knew", "likes", "liked", "got", "gets",
        "came", "comes", "been", "being", "won", "lost", "scored", "announced", "reported",
    ]
    private static let trailingIncomplete: Set<String> = [
        "and", "or", "but", "um", "uh", "like", "to", "the", "a", "an", "in", "on", "for", "of", "with", "at", "from", "into", "that", "this",
    ]
    private static let insertPhrases: Set<String> = [
        "insert that", "insert it", "insert the answer", "insert the last answer", "insert your answer",
        "type the answer", "type the last answer", "type your answer", "type that answer",
        "write the answer", "paste the answer",
    ]

    private static func words(_ text: String) -> [String] {
        let folded = SafetyGate.fold(text)
            .replacingOccurrences(of: "?", with: " ? ")
            .replacingOccurrences(of: "’", with: "'")
        return folded.split { !$0.isLetter && !$0.isNumber && $0 != "?" && $0 != "'" }.map(String.init).filter { !$0.isEmpty }
    }

    private static func opener(of ws: [String]) -> String {
        var i = 0
        while i < ws.count - 1 && lead.contains(ws[i]) { i += 1 }
        return ws.indices.contains(i) ? ws[i] : ""
    }

    public static func isAddressed(_ text: String) -> (addressed: Bool, reason: String?) {
        let ws = words(text)
        guard !ws.isEmpty else { return (true, nil) }
        let line = " \(ws.joined(separator: " ")) "
        if ws.contains(where: { names.contains($0) }) { return (true, nil) }

        let clauses = text.components(separatedBy: CharacterSet(charactersIn: ".,!;\n"))
            .flatMap { $0.replacingOccurrences(of: " and ", with: "\u{0}", options: .caseInsensitive)
                .replacingOccurrences(of: " then ", with: "\u{0}", options: .caseInsensitive)
                .split(separator: "\u{0}").map(String.init) }
        if clauses.contains(where: { verbs.contains(opener(of: words($0))) }) { return (true, nil) }
        if asks.contains(where: { line.contains(" \($0) ") }) { return (true, nil) }

        if chat.contains(where: { line.contains(" \($0) ") }) || ws.allSatisfy({ filler.contains($0) || $0 == "?" }) {
            return (false, "chatter")
        }
        let first = opener(of: ws)
        if ws.contains("?") || questions.contains(first) || ws.contains(where: { screen.contains($0) || person.contains($0) }) {
            return (true, nil)
        }
        if ws.count >= 4 && ws.contains(where: { narration.contains($0) }) {
            return (false, "narration")
        }
        return (true, nil)
    }

    public static func isInsertAnswer(_ text: String) -> Bool {
        var ws = words(text).filter { $0 != "?" }
        while ws.count > 1 && (lead.contains(ws[0]) || names.contains(ws[0])) { ws.removeFirst() }
        if ws.last == "please" { ws.removeLast() }
        return insertPhrases.contains(ws.joined(separator: " "))
    }

    public static func looksCompleteForEarlyStart(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasSuffix(",") else { return false }
        let ws = words(trimmed).filter { $0 != "?" }
        guard let last = ws.last, !trailingIncomplete.contains(last) else { return false }
        if trimmed.hasSuffix(".") || trimmed.hasSuffix("!") || trimmed.hasSuffix("?") {
            return ws.count >= 2
        }
        let first = opener(of: ws)
        return ws.count >= 2 && (verbs.contains(first) || questions.contains(first))
    }

    public static func normalizedForComparison(_ text: String) -> String {
        words(text).filter { $0 != "?" }.joined(separator: " ")
    }
}
