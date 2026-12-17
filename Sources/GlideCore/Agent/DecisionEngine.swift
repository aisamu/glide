import Foundation

public struct DecisionResult: Sendable {
    public var choiceIndex: Int
    public var confidence: Double
    public var usedLogprobs: Bool
}

/// Single-forward-pass first-token logprobs decision engine (localdive-inspired).
/// Scores a compact list of labeled candidates (A, B, C, ...) in 1 token instead of generating prose.
public enum DecisionEngine {
    private static let letters = ["A", "B", "C", "D", "E", "F", "G", "H"]

    public static func pick(
        question: String,
        candidates: [String],
        provider: (any ModelProvider)?,
        minConfidence: Double = 0.72
    ) async -> DecisionResult {
        guard !candidates.isEmpty else {
            return DecisionResult(choiceIndex: 0, confidence: 0, usedLogprobs: false)
        }
        if candidates.count == 1 {
            return DecisionResult(choiceIndex: 0, confidence: 1.0, usedLogprobs: false)
        }

        let capped = Array(candidates.prefix(letters.count))
        guard let provider else {
            return heuristicPick(question: question, candidates: capped)
        }

        let optionsText = capped.enumerated().map { "\(letters[$0.offset])) \($0.element)" }.joined(separator: "\n")
        let req = ModelRequest(
            systemPrompt: "Reply with ONLY the single letter (A-\(letters[capped.count - 1])) of the best option.",
            userPrompt: "\(question)\n\n\(optionsText)",
            maxTokens: 1,
            temperature: 0.0,
            requestLogprobs: true,
            cacheSystemPrompt: false
        )

        guard let resp = try? await provider.complete(req) else {
            return heuristicPick(question: question, candidates: capped)
        }

        if !resp.firstTokenProbs.isEmpty {
            var bestIdx = 0
            var bestProb = -1.0
            for (i, letter) in letters.prefix(capped.count).enumerated() {
                let p = resp.firstTokenProbs[letter] ?? resp.firstTokenProbs[letter.lowercased()] ?? 0
                if p > bestProb {
                    bestProb = p
                    bestIdx = i
                }
            }
            if bestProb >= 0 {
                return DecisionResult(choiceIndex: bestIdx, confidence: bestProb, usedLogprobs: true)
            }
        }

        let token = resp.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1).uppercased()
        if let idx = letters.firstIndex(of: token), idx < capped.count {
            return DecisionResult(choiceIndex: idx, confidence: minConfidence, usedLogprobs: false)
        }
        return heuristicPick(question: question, candidates: capped)
    }

    /// Zero-token lexical overlap fallback when no logprobs provider is configured.
    public static func heuristicPick(question: String, candidates: [String]) -> DecisionResult {
        let qWords = Set(AccessibilityReader.normalizeLabel(question).split(separator: " ").map(String.init))
        var bestIdx = 0
        var bestScore = -1.0
        for (i, c) in candidates.enumerated() {
            let cWords = Set(AccessibilityReader.normalizeLabel(c).split(separator: " ").map(String.init))
            let overlap = Double(qWords.intersection(cWords).count)
            let denom = Double(max(1, cWords.count))
            let score = overlap / denom
            if score > bestScore {
                bestScore = score
                bestIdx = i
            }
        }
        return DecisionResult(choiceIndex: bestIdx, confidence: min(0.95, max(0.2, bestScore)), usedLogprobs: false)
    }
}
