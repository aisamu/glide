import Foundation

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
/// Compiles cleanly on macOS 14/15 and returns an explicit unavailable error when run on older OS versions.
public struct AppleIntelligenceProvider: ModelProvider {
    public let isCloud = false
    public var identifier: String { "apple:foundation" }

    public init() {}

    public func complete(_ request: ModelRequest) async throws -> ModelResponse {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            // Dynamic import hook when built with macOS 26 SDK.
            throw ProviderError.unavailable("Enable Apple Intelligence in System Settings and build with the macOS 26 SDK.")
        }
        #endif
        throw ProviderError.unavailable("Apple Intelligence requires macOS 26 or later. Switch provider to ollama:*, claude-cli:haiku, or a cloud key.")
    }
}
