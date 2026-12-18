import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Coding-agent CLI subscription provider (Claude Code CLI / Codex CLI, inspired by Altitude).
/// Runs with CLI tools and MCP servers disabled so it acts strictly as a text model and never touches files.
public struct CLIProvider: ModelProvider {
    public enum Tool: String, Sendable {
        case claude
        case codex
    }

    public let tool: Tool
    public let model: String
    public let isCloud = true
    public var identifier: String { "\(tool.rawValue)-cli:\(model)" }

    public init(tool: Tool, model: String) {
        self.tool = tool
        self.model = model
    }

    public func complete(_ request: ModelRequest) async throws -> ModelResponse {
        let start = CFAbsoluteTimeGetCurrent()
        let combined = request.systemPrompt + "\n\n" + request.userPrompt
        let res: (exitCode: Int32, stdout: String, stderr: String)

        switch tool {
        case .claude:
            var args = ["-p", combined, "--output-format", "text", "--tools", "", "--no-session-persistence"]
            if !model.isEmpty { args.append(contentsOf: ["--model", model]) }
            res = MacOSBridge.runProcess("/usr/bin/env", args: ["claude"] + args, timeout: 60)
        case .codex:
            var args = ["exec", "--skip-git-repo-check", combined]
            if !model.isEmpty { args.append(contentsOf: ["--model", model]) }
            res = MacOSBridge.runProcess("/usr/bin/env", args: ["codex"] + args, timeout: 60)
        }

        guard res.exitCode == 0 else {
            throw ProviderError.unavailable("\(tool.rawValue) CLI failed: \(SecretScrubber.scrub(res.stderr.prefix(200).description))")
        }
        return ModelResponse(
            text: res.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
            inferMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        )
    }
}

/// Conditional Apple Intelligence (`FoundationModels`) provider for macOS 26+.
/// Compiles cleanly on macOS 14/15 and checks live model availability on macOS 26+.
public struct AppleIntelligenceProvider: ModelProvider {
    public let isCloud = false
    public var identifier: String { "apple:foundation" }

    public init() {}

    /// True only when compiled with the macOS 26+ SDK, running on macOS 26+, and Apple Intelligence is ready.
    public static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            return SystemLanguageModel.default.isAvailable
        }
        #endif
        return false
    }

    public func complete(_ request: ModelRequest) async throws -> ModelResponse {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            guard SystemLanguageModel.default.isAvailable else {
                throw ProviderError.unavailable("Apple Intelligence is unavailable on this Mac. Enable it in System Settings or switch provider (e.g. ollama:*).")
            }
            let start = CFAbsoluteTimeGetCurrent()
            let session = LanguageModelSession(instructions: request.systemPrompt)
            let options = request.temperature <= 0
                ? GenerationOptions(sampling: .greedy, maximumResponseTokens: request.maxTokens)
                : GenerationOptions(temperature: request.temperature, maximumResponseTokens: request.maxTokens)
            let response = try await session.respond(to: request.userPrompt, options: options)
            let text = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
            return ModelResponse(
                text: text,
                inputTokens: max(0, (request.systemPrompt.count + request.userPrompt.count) / 4),
                outputTokens: max(0, text.count / 4),
                inferMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            )
        }
        #endif
        throw ProviderError.unavailable("Apple Intelligence requires macOS 26 or later. Switch provider to ollama:*, claude-cli:haiku, or a cloud key.")
    }
}
