import Foundation

/// Stdio JSON-RPC 2.0 MCP server so Claude Code, Codex, Cursor, Antigravity, Raycast, and Hermes
/// can drive Glide's 7-tier engine with token-efficient AX+OCR snapshots and the same SafetyGate.
public actor MCPServer {
    private let dispatcher: DaemonDispatcher

    public init(dispatcher: DaemonDispatcher) {
        self.dispatcher = dispatcher
    }

    public func runStdio() async {
        let stdin = FileHandle.standardInput
        var buffer = Data()

        while true {
            let chunk = stdin.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)

            while let nl = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let lineData = buffer[..<nl]
                buffer = Data(buffer[buffer.index(after: nl)...])
                guard !lineData.isEmpty,
                      let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { continue }
                await handleMessage(obj)
            }
        }
    }

    private func handleMessage(_ msg: [String: Any]) async {
        let id = msg["id"]
        guard let method = msg["method"] as? String else { return }
        let params = (msg["params"] as? [String: Any]) ?? [:]

        switch method {
        case "initialize":
            sendResult(id: id, result: [
                "protocolVersion": "2024-11-05",
                "capabilities": ["tools": [:]],
                "serverInfo": ["name": "glide", "version": "0.1.0"],
            ])

        case "notifications/initialized":
            return

        case "tools/list":
            sendResult(id: id, result: ["tools": Self.toolDefinitions])

        case "tools/call":
            guard let name = params["name"] as? String else {
                sendError(id: id, code: -32602, message: "Missing tool name")
                return
            }
            let args = (params["arguments"] as? [String: Any]) ?? [:]
            let resultText = await callTool(name: name, args: args)
            sendResult(id: id, result: [
                "content": [["type": "text", "text": resultText]],
            ])

        default:
            if id != nil {
                sendError(id: id, code: -32601, message: "Method not found: \(method)")
            }
        }
    }

    public static var toolNames: [String] {
        toolDefinitions.compactMap { $0["name"] as? String }
    }

    public func callTool(name: String, params: [String: AnyCodableValue]) async -> String {
        let rpcMethod: String
        var rpcParams = params

        switch name {
        case "screen_snapshot": rpcMethod = "snapshot"
        case "desktop_do":
            rpcMethod = "do"
            // Never let an MCP caller self-bypass review mode or risky-action confirmations.
            rpcParams["autoApprove"] = .bool(false)
        case "desktop_approve":
            return "Denied: MCP callers cannot approve pending actions. Ask the user to approve in the Glide overlay, Raycast, Remote PWA, or via `glide approve`."
        case "desktop_find": rpcMethod = "find"
        case "desktop_guide": rpcMethod = "guide"
        case "manage_windows": rpcMethod = "tile"
        case "run_shortcut": rpcMethod = "shortcut"
        case "show_numbers": rpcMethod = "numbers"
        case "stop_agent": rpcMethod = "stop"
        default:
            return "Unknown tool '\(name)'"
        }

        let resp = await dispatcher.handle(DaemonRequest(method: rpcMethod, params: rpcParams))
        if let result = resp.result,
           let data = try? JSONEncoder().encode(result),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return resp.error ?? (resp.ok ? "ok" : "error")
    }

    private func callTool(name: String, args: [String: Any]) async -> String {
        var rpcParams: [String: AnyCodableValue] = [:]
        if let data = try? JSONSerialization.data(withJSONObject: args),
           let decoded = try? JSONDecoder().decode([String: AnyCodableValue].self, from: data) {
            rpcParams = decoded
        }
        return await callTool(name: name, params: rpcParams)
    }

    private func sendResult(id: Any?, result: Any) {
        var payload: [String: Any] = ["jsonrpc": "2.0", "result": result]
        if let id { payload["id"] = id }
        writeJSON(payload)
    }

    private func sendError(id: Any?, code: Int, message: String) {
        var payload: [String: Any] = ["jsonrpc": "2.0", "error": ["code": code, "message": message]]
        if let id { payload["id"] = id }
        writeJSON(payload)
    }

    private func writeJSON(_ obj: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        data.append(UInt8(ascii: "\n"))
        FileHandle.standardOutput.write(data)
    }

    private static var toolDefinitions: [[String: Any]] {
        [
        [
            "name": "screen_snapshot",
            "description": "Return a compact, token-efficient numbered list of visible macOS controls (AX tree, plus optional Apple Vision OCR). Uses zero pixels.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "ocr": ["type": "boolean", "description": "Also run Apple Vision OCR (default false)."],
                ],
            ],
        ],
        [
            "name": "desktop_do",
            "description": "Execute a natural-language desktop command or Glide DSL through the 6-tier escalation ladder and SafetyGate. Risky actions require user approval outside MCP.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "text": ["type": "string", "description": "Instruction or DSL line (e.g. 'click #4', 'scroll down', 'tile Safari left')."],
                    "mode": ["type": "string", "enum": ["guide", "review", "assist", "background", "drive", "dry-run"]],
                ],
                "required": ["text"],
            ],
        ],
        [
            "name": "desktop_find",
            "description": "Locate a UI control via Accessibility tree first, then Apple Vision OCR.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": ["type": "string"],
                ],
                "required": ["query"],
            ],
        ],
        [
            "name": "desktop_guide",
            "description": "Highlight a control on screen with a ring/arrow/label without clicking.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "target": ["type": "string"],
                ],
                "required": ["target"],
            ],
        ],
        [
            "name": "manage_windows",
            "description": "Tile or move the active (or named) macOS window instantly via Accessibility.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "layout": ["type": "string", "enum": WindowTile.allCases.map(\.rawValue)],
                    "app": ["type": "string"],
                ],
                "required": ["layout"],
            ],
        ],
        [
            "name": "run_shortcut",
            "description": "Run an Apple Shortcut by name with optional text input.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "name": ["type": "string"],
                    "input": ["type": "string"],
                ],
                "required": ["name"],
            ],
        ],
        [
            "name": "show_numbers",
            "description": "Toggle numbered hint overlays across visible controls.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "show": ["type": "boolean"],
                ],
            ],
        ],
        [
            "name": "stop_agent",
            "description": "Immediately cancel any running Glide task and clear overlays.",
            "inputSchema": ["type": "object", "properties": [:]],
        ],
    ]
    }
}
