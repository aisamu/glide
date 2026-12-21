import Foundation
import os

public struct DaemonRequest: Codable, Sendable {
    public var id: String
    public var method: String
    public var params: [String: AnyCodableValue]

    public init(id: String = UUID().uuidString, method: String, params: [String: AnyCodableValue] = [:]) {
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct DaemonResponse: Codable, Sendable {
    public var id: String
    public var ok: Bool
    public var result: AnyCodableValue?
    public var error: String?

    public init(id: String, ok: Bool, result: AnyCodableValue? = nil, error: String? = nil) {
        self.id = id
        self.ok = ok
        self.result = result
        self.error = error
    }
}

public enum AnyCodableValue: Codable, Sendable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([AnyCodableValue])
    case object([String: AnyCodableValue])
    case null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int.self) { self = .int(i) }
        else if let d = try? c.decode(Double.self) { self = .double(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([AnyCodableValue].self) { self = .array(a) }
        else if let o = try? c.decode([String: AnyCodableValue].self) { self = .object(o) }
        else { self = .null }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .bool(let b): try c.encode(b)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        case .null: try c.encodeNil()
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var intValue: Int? {
        if case .int(let i) = self { return i }
        return nil
    }

    public var doubleValue: Double? {
        if case .double(let d) = self { return d }
        if case .int(let i) = self { return Double(i) }
        return nil
    }

    public var stringArray: [String]? {
        if case .array(let a) = self { return a.compactMap(\.stringValue) }
        return nil
    }

    public static func fromEncodable<T: Encodable>(_ value: T) -> AnyCodableValue {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let data = try? enc.encode(value),
              let v = try? dec.decode(AnyCodableValue.self, from: data) else {
            return .null
        }
        return v
    }
}

public protocol DaemonUIHandler: Sendable {
    func toggleOverlay(listen: Bool) async
    func clearAnnotations() async
}

/// Shared RPC dispatcher used by both `DaemonServer` (Unix socket) and `MCPServer` / CLI.
public actor DaemonDispatcher {
    public let engine: EscalationEngine
    private var uiHandler: (any DaemonUIHandler)?
    private var remoteServer: RemoteServer?
    private let uiKeyLock = OSAllocatedUnfairLock<String?>(initialState: nil)

    public init(engine: EscalationEngine, uiHandler: (any DaemonUIHandler)? = nil) {
        self.engine = engine
        self.uiHandler = uiHandler
    }

    /// Synchronously sets the active `ui.key` required by `approve` RPC calls (nil disables gate for in-process/CLI).
    public nonisolated func setUIKey(_ key: String?) {
        uiKeyLock.withLock { $0 = key }
    }

    public nonisolated func currentUIKey() -> String? {
        uiKeyLock.withLock { $0 }
    }

    public func setRemoteServer(_ server: RemoteServer?) {
        self.remoteServer = server
    }

    public func handle(_ req: DaemonRequest) async -> DaemonResponse {
        let p = req.params
        switch req.method {
        case "ping", "status":
            let cfg = await engine.store.loadConfig()
            let perms = PermissionManager.check()
            let recent = await engine.store.recentTelemetry(limit: 100)
            let savedCalls = recent.count { $0.inputTokens == 0 && $0.outcome == "ok" }
            let totalTokens = recent.reduce(0) { $0 + $1.inputTokens + $1.outputTokens }
            return DaemonResponse(id: req.id, ok: true, result: .object([
                "version": .string("0.1.0"),
                "provider": .string(cfg.provider),
                "sttEngine": .string(cfg.sttEngine),
                "sttModel": .string(cfg.sttModel),
                "mode": .string(cfg.delegationMode.rawValue),
                "allowCloud": .bool(cfg.allowCloud),
                "hardwareProfile": .string(GlideConfig.hardwareProfileName()),
                "permissions": AnyCodableValue.fromEncodable(perms),
                "zeroTokenRuns": .int(savedCalls),
                "totalRuns": .int(recent.count),
                "totalTokens": .int(totalTokens),
            ]))

        case "do":
            guard let text = p["text"]?.stringValue, !text.isEmpty else {
                return DaemonResponse(id: req.id, ok: false, error: "Missing 'text' parameter.")
            }
            let mode = p["mode"]?.stringValue.flatMap(DelegationMode.init(rawValue:))
            let provider = p["provider"]?.stringValue
            let practice = p["practice"]?.boolValue ?? false
            let autoApprove = p["autoApprove"]?.boolValue ?? false
            let forceVision = p["forceVision"]?.boolValue ?? false
            let res = await engine.run(
                request: text,
                modeOverride: mode,
                providerOverride: provider,
                practiceMode: practice,
                autoApprove: autoApprove,
                forceVision: forceVision
            )
            return DaemonResponse(id: req.id, ok: true, result: AnyCodableValue.fromEncodable(res))

        case "ask":
            guard let q = p["question"]?.stringValue ?? p["text"]?.stringValue, !q.isEmpty else {
                return DaemonResponse(id: req.id, ok: false, error: "Missing 'question' parameter.")
            }
            let provider = p["provider"]?.stringValue
            let forceVision = p["forceVision"]?.boolValue ?? false
            let res = await engine.ask(question: q, providerOverride: provider, forceVision: forceVision)
            return DaemonResponse(id: req.id, ok: true, result: AnyCodableValue.fromEncodable(res))

        case "guide":
            guard let target = p["target"]?.stringValue ?? p["text"]?.stringValue, !target.isEmpty else {
                return DaemonResponse(id: req.id, ok: false, error: "Missing 'target' parameter.")
            }
            let res = await engine.run(request: target, modeOverride: .guide)
            return DaemonResponse(id: req.id, ok: true, result: AnyCodableValue.fromEncodable(res))

        case "approve":
            if let expected = currentUIKey() {
                let provided = p["uiKey"]?.stringValue
                guard UIKeyManager.verify(provided, against: expected) else {
                    return DaemonResponse(
                        id: req.id,
                        ok: false,
                        error: "Only a trusted Glide UI (overlay, Raycast, Remote PWA, or CLI with ui.key) can approve actions."
                    )
                }
            }
            guard let cmd = p["command"]?.stringValue, !cmd.isEmpty else {
                return DaemonResponse(id: req.id, ok: false, error: "Missing 'command' parameter.")
            }
            let mode = p["mode"]?.stringValue.flatMap(DelegationMode.init(rawValue:))
            let allowForSession = p["allowForSession"]?.boolValue ?? false
            let res = await engine.approveAndExecute(dslLine: cmd, modeOverride: mode, allowForSession: allowForSession)
            return DaemonResponse(id: req.id, ok: res.ok, result: AnyCodableValue.fromEncodable(res))

        case "undo":
            let msg = await ActionJournal.shared.rewindLastTask()
            return DaemonResponse(id: req.id, ok: true, result: .object(["message": .string(msg)]))

        case "watch":
            guard let text = p["text"]?.stringValue, !text.isEmpty else {
                return DaemonResponse(id: req.id, ok: false, error: "Missing 'text' parameter.")
            }
            let res = await engine.run(request: text)
            return DaemonResponse(id: req.id, ok: true, result: AnyCodableValue.fromEncodable(res))

        case "watchers.cancel":
            await MainActor.run { LocalWatcherManager.shared.cancelAll() }
            return DaemonResponse(id: req.id, ok: true, result: .object(["cancelled": .bool(true)]))

        case "snapshot":
            let cfg = await engine.store.loadConfig()
            let includeOCR = p["ocr"]?.boolValue ?? false
            let obs = await engine.perception.observe(config: cfg, includeOCR: includeOCR, includeImage: false)
            return DaemonResponse(id: req.id, ok: true, result: .object([
                "digest": .string(obs.snapshot.compactDigest()),
                "snapshot": AnyCodableValue.fromEncodable(obs.snapshot),
                "durationMs": .double(obs.durationMs),
            ]))

        case "numbers":
            let show = p["show"]?.boolValue ?? true
            if show {
                let res = await engine.run(request: "show numbers", autoApprove: true)
                let snap = await engine.perception.lastSnapshot()
                return DaemonResponse(id: req.id, ok: true, result: .object([
                    "summary": .string(res.summary),
                    "elements": AnyCodableValue.fromEncodable(snap?.elements ?? []),
                    "appName": .string(snap?.appName ?? ""),
                ]))
            } else {
                _ = await engine.run(request: "hide numbers", autoApprove: true)
                return DaemonResponse(id: req.id, ok: true, result: .object(["hidden": .bool(true)]))
            }

        case "find":
            guard let query = p["query"]?.stringValue, !query.isEmpty else {
                return DaemonResponse(id: req.id, ok: false, error: "Missing 'query'.")
            }
            let cfg = await engine.store.loadConfig()
            var obs = await engine.perception.observe(config: cfg, includeOCR: false, includeImage: false)
            var (match, unique) = AccessibilityReader.match(query: query, in: obs.snapshot.elements)
            if match == nil {
                obs = await engine.perception.observe(config: cfg, includeOCR: true, includeImage: false)
                (match, unique) = AccessibilityReader.match(query: query, in: obs.snapshot.elements)
                if let exactHit = await engine.perception.findOCRText(query, config: cfg) {
                    match = ScreenElement(
                        index: match?.index ?? 0,
                        role: "AXStaticText",
                        label: exactHit.text,
                        frame: exactHit.frame,
                        source: .visionOCR,
                        confidence: exactHit.confidence
                    )
                }
            }
            return DaemonResponse(id: req.id, ok: match != nil, result: .object([
                "found": .bool(match != nil),
                "unique": .bool(unique),
                "usedOCR": .bool(obs.snapshot.usedOCR),
                "element": match.map(AnyCodableValue.fromEncodable) ?? .null,
            ]))

        case "tile":
            guard let layoutStr = p["layout"]?.stringValue, let layout = WindowTile(rawValue: layoutStr) else {
                return DaemonResponse(id: req.id, ok: false, error: "Invalid 'layout'.")
            }
            let app = p["app"]?.stringValue
            let r = WindowManager.tile(appName: app, layout: layout)
            return DaemonResponse(id: req.id, ok: r.ok, result: .object(["message": .string(r.message)]), error: r.ok ? nil : r.message)

        case "shortcut":
            guard let name = p["name"]?.stringValue else {
                return DaemonResponse(id: req.id, ok: false, error: "Missing 'name'.")
            }
            let r = MacOSBridge.runShortcut(name: name, input: p["input"]?.stringValue)
            return DaemonResponse(id: req.id, ok: r.ok, result: .object(["message": .string(r.message)]), error: r.ok ? nil : r.message)

        case "transcribe_file":
            guard let path = p["path"]?.stringValue, !path.isEmpty else {
                return DaemonResponse(id: req.id, ok: false, error: "Missing 'path'.")
            }
            let cfg = await engine.store.loadConfig()
            let model = p["model"]?.stringValue.flatMap(FluidSTTModel.init(rawValue:)) ?? FluidSTTModel(rawValue: cfg.sttModel) ?? .ultra
            do {
                let res = try await FluidAudioSTT.shared.transcribeFile(url: URL(fileURLWithPath: path), model: model)
                return DaemonResponse(id: req.id, ok: true, result: .object([
                    "text": .string(res.text),
                    "engine": .string(res.engine),
                    "model": .string(res.model),
                    "latencyMs": .double(res.latencyMs),
                ]))
            } catch {
                return DaemonResponse(id: req.id, ok: false, error: error.localizedDescription)
            }

        case "toggle_voice":
            let listen = p["listen"]?.boolValue ?? true
            await uiHandler?.toggleOverlay(listen: listen)
            return DaemonResponse(id: req.id, ok: true, result: .object(["toggled": .bool(true)]))

        case "clear_overlay":
            await uiHandler?.clearAnnotations()
            _ = await engine.run(request: "hide numbers", autoApprove: true)
            return DaemonResponse(id: req.id, ok: true)

        case "stop":
            await engine.cancel()
            await MainActor.run { LocalWatcherManager.shared.cancelAll() }
            await uiHandler?.clearAnnotations()
            return DaemonResponse(id: req.id, ok: true, result: .object(["stopped": .bool(true)]))

        case "workflows.list":
            let items = await engine.store.loadWorkflows()
            return DaemonResponse(id: req.id, ok: true, result: AnyCodableValue.fromEncodable(items))

        case "workflows.save":
            guard let name = p["name"]?.stringValue,
                  let trigger = p["trigger"]?.stringValue,
                  let steps = p["steps"]?.stringArray else {
                return DaemonResponse(id: req.id, ok: false, error: "Expected name, trigger, and steps[].")
            }
            let wf = SavedWorkflow(name: name, trigger: trigger, description: p["description"]?.stringValue ?? "", steps: steps)
            try? await engine.store.saveWorkflow(wf)
            return DaemonResponse(id: req.id, ok: true, result: AnyCodableValue.fromEncodable(wf))

        case "workflows.delete":
            guard let id = p["id"]?.stringValue else { return DaemonResponse(id: req.id, ok: false, error: "Missing id.") }
            try? await engine.store.deleteWorkflow(id: id)
            return DaemonResponse(id: req.id, ok: true)

        case "notes.list":
            let items = await engine.store.loadAppNotes(for: p["app"]?.stringValue)
            return DaemonResponse(id: req.id, ok: true, result: AnyCodableValue.fromEncodable(items))

        case "notes.add":
            guard let app = p["app"]?.stringValue, let note = p["note"]?.stringValue else {
                return DaemonResponse(id: req.id, ok: false, error: "Expected app and note.")
            }
            if let item = try? await engine.store.addAppNote(appName: app, note: note) {
                return DaemonResponse(id: req.id, ok: true, result: AnyCodableValue.fromEncodable(item))
            }
            return DaemonResponse(id: req.id, ok: false, error: "Failed to save note.")

        case "notes.delete":
            guard let id = p["id"]?.stringValue else { return DaemonResponse(id: req.id, ok: false, error: "Missing id.") }
            try? await engine.store.deleteAppNote(idOrApp: id)
            return DaemonResponse(id: req.id, ok: true)

        case "memory.list":
            let snap = await engine.store.memory.list()
            return DaemonResponse(id: req.id, ok: true, result: AnyCodableValue.fromEncodable(snap))

        case "memory.forget":
            guard let id = p["id"]?.stringValue, !id.isEmpty else {
                return DaemonResponse(id: req.id, ok: false, error: "Missing 'id'.")
            }
            await engine.store.memory.forget(id: id)
            return DaemonResponse(id: req.id, ok: true)

        case "memory.clear":
            await engine.store.memory.clear()
            return DaemonResponse(id: req.id, ok: true)

        case "config.get":
            let cfg = await engine.store.loadConfig()
            return DaemonResponse(id: req.id, ok: true, result: AnyCodableValue.fromEncodable(cfg))

        case "config.set":
            var cfg = await engine.store.loadConfig()
            if let m = p["mode"]?.stringValue.flatMap(DelegationMode.init(rawValue:)) { cfg.delegationMode = m }
            if let prov = p["provider"]?.stringValue { cfg.provider = prov }
            if let cloud = p["allowCloud"]?.boolValue { cfg.allowCloud = cloud }
            if let speak = p["speakReplies"]?.boolValue { cfg.speakReplies = speak }
            if let vm = p["voiceMode"]?.stringValue.flatMap(VoiceMode.init(rawValue:)) { cfg.voiceMode = vm }
            if let ds = p["dictationStyle"]?.stringValue.flatMap(DictationStyle.init(rawValue:)) { cfg.dictationStyle = ds }
            if let ac = p["addressCheck"]?.boolValue { cfg.addressCheck = ac }
            if let es = p["earlyStart"]?.boolValue { cfg.earlyStart = es }
            if let mem = p["memoryEnabled"]?.boolValue { cfg.memoryEnabled = mem }
            if let kokoro = p["kokoroLocalURL"]?.stringValue { cfg.kokoroLocalURL = kokoro.isEmpty ? nil : kokoro }
            if let voice = p["ttsVoice"]?.stringValue { cfg.ttsVoice = voice.isEmpty ? nil : voice }
            if let rate = p["ttsRate"]?.doubleValue { cfg.ttsRate = max(0.5, min(2.0, rate)) }
            try? await engine.store.saveConfig(cfg)
            return DaemonResponse(id: req.id, ok: true, result: AnyCodableValue.fromEncodable(cfg))

        case "telemetry":
            let limit = p["limit"]?.intValue ?? 30
            let items = await engine.store.recentTelemetry(limit: limit)
            return DaemonResponse(id: req.id, ok: true, result: AnyCodableValue.fromEncodable(items))

        case "remote.status":
            let cfg = await engine.store.loadConfig()
            let srv = remoteServer?.status() ?? RemoteServerStatus(
                running: false,
                bindHost: cfg.remoteBindHost,
                port: cfg.remotePort,
                localURL: "http://\(cfg.remoteBindHost):\(cfg.remotePort)",
                connectedClients: 0,
                tokenConfigured: RemoteAuth.currentToken() != nil,
                keepAwakeActive: MacPowerMonitor.shared.isKeepAwakeActive,
                macState: MacPowerMonitor.shared.snapshot().state
            )
            let ts = TailscaleHelper.status()
            let power = MacPowerMonitor.shared.snapshot()
            return DaemonResponse(id: req.id, ok: true, result: .object([
                "enabled": .bool(cfg.remoteEnabled),
                "defaultTier": .string(cfg.remoteDefaultTier),
                "allowedUsers": .array(cfg.remoteAllowedUsers.map(AnyCodableValue.string)),
                "server": AnyCodableValue.fromEncodable(srv),
                "tailscale": AnyCodableValue.fromEncodable(ts),
                "power": AnyCodableValue.fromEncodable(power),
            ]))

        case "remote.enable":
            var cfg = await engine.store.loadConfig()
            let host = p["host"]?.stringValue ?? cfg.remoteBindHost
            let port = p["port"]?.intValue ?? cfg.remotePort
            guard RemoteAuth.isAllowedBindHost(host) else {
                return DaemonResponse(id: req.id, ok: false, error: RemoteServer.ServerError.disallowedBindHost(host).localizedDescription)
            }
            guard (1024...65535).contains(port) else {
                return DaemonResponse(id: req.id, ok: false, error: RemoteServer.ServerError.invalidPort(port).localizedDescription)
            }
            cfg.remoteEnabled = true
            cfg.remoteBindHost = host
            cfg.remotePort = port
            if let tier = p["tier"]?.stringValue, RemoteMirrorTier(rawValue: tier) != nil {
                cfg.remoteDefaultTier = tier
            }
            if let users = p["allowedUsers"]?.stringArray {
                cfg.remoteAllowedUsers = users
            }
            try? await engine.store.saveConfig(cfg)
            let token = RemoteAuth.getOrCreateToken()
            if let srv = remoteServer {
                do {
                    try srv.start(bindHost: host, port: port)
                } catch {
                    return DaemonResponse(id: req.id, ok: false, error: error.localizedDescription)
                }
            }
            return DaemonResponse(id: req.id, ok: true, result: .object([
                "enabled": .bool(true),
                "bindHost": .string(host),
                "port": .int(port),
                "localURL": .string("http://\(host):\(port)"),
                "token": .string(token),
                "running": .bool(remoteServer?.status().running ?? false),
            ]))

        case "remote.disable":
            var cfg = await engine.store.loadConfig()
            cfg.remoteEnabled = false
            try? await engine.store.saveConfig(cfg)
            remoteServer?.stop()
            return DaemonResponse(id: req.id, ok: true, result: .object(["enabled": .bool(false)]))

        case "remote.rotate_token":
            let token = remoteServer?.rotateTokenAndDisconnect() ?? RemoteAuth.rotateToken()
            return DaemonResponse(id: req.id, ok: true, result: .object(["token": .string(token)]))

        case "remote.wake":
            let ok = MacPowerMonitor.shared.wakeDisplay()
            return DaemonResponse(id: req.id, ok: ok, result: AnyCodableValue.fromEncodable(MacPowerMonitor.shared.snapshot()))

        case "doctor":
            let perms = PermissionManager.check()
            let cfg = await engine.store.loadConfig()
            let hasOllama = FileManager.default.isExecutableFile(atPath: "/usr/local/bin/ollama")
                || FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/ollama")
            let keys: [String: AnyCodableValue] = [
                "anthropic": .bool(KeychainStore.resolveAPIKey(vendor: "anthropic") != nil),
                "openai": .bool(KeychainStore.resolveAPIKey(vendor: "openai") != nil),
                "gemini": .bool(KeychainStore.resolveAPIKey(vendor: "gemini") != nil),
                "openrouter": .bool(KeychainStore.resolveAPIKey(vendor: "openrouter") != nil),
                "groq": .bool(KeychainStore.resolveAPIKey(vendor: "groq") != nil),
            ]
            return DaemonResponse(id: req.id, ok: true, result: .object([
                "permissions": AnyCodableValue.fromEncodable(perms),
                "settingsURLs": AnyCodableValue.fromEncodable(PermissionManager.settingsURLs),
                "provider": .string(cfg.provider),
                "sttEngine": .string(cfg.sttEngine),
                "sttModel": .string(cfg.sttModel),
                "mode": .string(cfg.delegationMode.rawValue),
                "allowCloud": .bool(cfg.allowCloud),
                "hardwareProfile": .string(GlideConfig.hardwareProfileName()),
                "recommendedProvider": .string(GlideConfig.recommendedDefaultProvider()),
                "ollamaInstalled": .bool(hasOllama),
                "keys": .object(keys),
                "socketPath": .string(cfg.socketPath),
            ]))

        default:
            return DaemonResponse(id: req.id, ok: false, error: "Unknown method '\(req.method)'.")
        }
    }
}
