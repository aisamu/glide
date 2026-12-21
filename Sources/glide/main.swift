import Foundation
import GlideCore

@main
struct GlideCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let sub = args.first else {
            printUsage()
            return
        }
        let rest = Array(args.dropFirst())
        let jsonMode = rest.contains("--json")
        let filtered = rest.filter { $0 != "--json" }

        let store = StateStore()
        let engine = EscalationEngine(store: store)
        let dispatcher = DaemonDispatcher(engine: engine)

        switch sub {
        case "serve":
            let cfg = await store.loadConfig()
            let server = DaemonServer(socketPath: cfg.socketPath, dispatcher: dispatcher)
            let remote = RemoteServer(dispatcher: dispatcher)
            await dispatcher.setRemoteServer(remote)
            do {
                try server.start()
                print("Glide daemon listening on \(cfg.socketPath)")
                if cfg.remoteEnabled || filtered.contains("--remote") {
                    try remote.start(bindHost: cfg.remoteBindHost, port: cfg.remotePort)
                    print("Glide remote listening on http://\(cfg.remoteBindHost):\(cfg.remotePort)")
                }
                signal(SIGINT) { _ in exit(0) }
                signal(SIGTERM) { _ in exit(0) }
                try await Task.sleep(for: .seconds(365 * 24 * 3600))
            } catch {
                fputs("Error: \(error.localizedDescription)\n", stderr)
                exit(1)
            }

        case "mcp":
            let mcp = MCPServer(dispatcher: dispatcher)
            await mcp.runStdio()

        case "doctor":
            let resp = await dispatcher.handle(DaemonRequest(method: "doctor"))
            if jsonMode { printJSON(resp.result); return }
            let perms = PermissionManager.check()
            let cfg = await store.loadConfig()
            print("Glide v0.1.0 — Doctor")
            print("  Hardware profile : \(GlideConfig.hardwareProfileName()) (recommended: \(GlideConfig.recommendedDefaultProvider()))")
            print("  Active provider  : \(cfg.provider) (cloud: \(cfg.allowCloud ? "ON" : "OFF"))")
            print("  Speech-to-text   : \(cfg.sttEngine) / \(cfg.sttModel) (ANE CoreML)")
            print("  Delegation mode  : \(cfg.delegationMode.displayName)")
            print("  Daemon reachable : \(DaemonClient.isReachable(socketPath: cfg.socketPath) ? "yes" : "no (will auto-start)")")
            print("Permissions:")
            print("  Accessibility    : \(perms.accessibility ? "OK" : "MISSING -> \(PermissionManager.settingsURLs["accessibility"]!)")")
            print("  Screen Recording : \(perms.screenRecording ? "OK" : "MISSING -> \(PermissionManager.settingsURLs["screenRecording"]!)")")
            print("  Microphone       : \(perms.microphone ? "OK" : "optional -> \(PermissionManager.settingsURLs["microphone"]!)")")
            print("  Speech Recog.    : \(perms.speechRecognition ? "OK" : "optional -> \(PermissionManager.settingsURLs["speechRecognition"]!)")")
            print("  Input Monitoring : \(perms.inputMonitoring ? "OK" : "MISSING for the app's hotkeys (⌃Space talk, ⌃⌥Space pill, Esc-Esc stop) -> \(PermissionManager.settingsURLs["inputMonitoring"]!)")")
            print("API Keys (presence only):")
            for v in ["anthropic", "openai", "gemini", "openrouter", "groq"] {
                print("  \(v.padding(toLength: 16, withPad: " ", startingAt: 0)) : \(KeychainStore.resolveAPIKey(vendor: v) != nil ? "set" : "-")")
            }

        case "stt-setup":
            let modelName = filtered.first ?? "ultra"
            guard let model = FluidSTTModel(rawValue: modelName) else {
                print("Available FluidAudio ANE models:")
                for m in FluidSTTModel.allCases { print("  \(m.rawValue.padding(toLength: 12, withPad: " ", startingAt: 0)) \(m.summary)") }
                exit(1)
            }
            print("Downloading & compiling \(model.summary) for Apple Neural Engine...")
            let t0 = CFAbsoluteTimeGetCurrent()
            do {
                try await FluidAudioSTT.shared.ensureLoaded(model: model)
                var cfg = await store.loadConfig()
                cfg.sttEngine = "fluidaudio"
                cfg.sttModel = model.rawValue
                try? await store.saveConfig(cfg)
                print(String(format: "Ready in %.1f s (saved as active STT model).", CFAbsoluteTimeGetCurrent() - t0))
            } catch {
                fputs("STT setup failed: \(error.localizedDescription)\n", stderr)
                exit(1)
            }

        case "transcribe":
            guard let path = filtered.first else { fputs("Usage: glide transcribe <audio-file> [model]\n", stderr); exit(1) }
            let cfg = await store.loadConfig()
            let absPath = URL(fileURLWithPath: path).path
            // Fast path: delegate to warm GlideApp daemon (~120 ms instead of cold-loading CoreML).
            var rpcParams: [String: AnyCodableValue] = ["path": .string(absPath)]
            if filtered.count >= 2 { rpcParams["model"] = .string(filtered[1]) }
            if let daemonResp = DaemonClient.send(DaemonRequest(method: "transcribe_file", params: rpcParams), socketPath: cfg.socketPath),
               daemonResp.ok, let resObj = daemonResp.result {
                if jsonMode { printJSON(resObj); return }
                if case .object(let dict) = resObj, let text = dict["text"]?.stringValue {
                    print(text)
                    return
                }
            }
            let model = (filtered.count >= 2 ? FluidSTTModel(rawValue: filtered[1]) : nil) ?? FluidSTTModel(rawValue: cfg.sttModel) ?? .ultra
            do {
                let res = try await FluidAudioSTT.shared.transcribeFile(url: URL(fileURLWithPath: absPath), model: model)
                if jsonMode { printJSON(["text": res.text, "engine": res.engine, "model": res.model]); return }
                print(res.text)
                fputs(String(format: "[%@/%@ %.0f ms]\n", res.engine, res.model, res.latencyMs), stderr)
            } catch {
                fputs("Transcribe failed: \(error.localizedDescription)\n", stderr)
                exit(1)
            }

        case "demo":
            print("Running offline Practice sandbox demo (0 permissions, 0 API keys, 0 tokens)...")
            let prompts = [
                "Circle Star",
                "Could you please click the Star button?",
                "Click Color then click Star",
            ]
            for p in prompts {
                let res = await engine.run(request: p, modeOverride: .drive, providerOverride: "fake:demo", practiceMode: true, autoApprove: true)
                print(String(format: "  [%@] %@ -> %@ (%.2f ms, %d tok)", res.tier.label, p, res.summary, res.totalMs, res.totalInputTokens + res.totalOutputTokens))
            }

        case "bench":
            let iterations = 30
            var times: [Double] = []
            for _ in 0..<iterations {
                let res = await engine.run(request: "Could you click the Star button?", modeOverride: .drive, practiceMode: true, autoApprove: true)
                times.append(res.totalMs)
            }
            times.sort()
            let median = times[times.count / 2]
            print(String(format: "Practice exact-label benchmark (%d runs): median=%.3f ms, min=%.3f ms, max=%.3f ms (0 tokens)", iterations, median, times.first ?? 0, times.last ?? 0))

            var scrollTimes: [Double] = []
            for _ in 0..<iterations {
                let t0 = CFAbsoluteTimeGetCurrent()
                _ = await engine.router.route("scroll down")
                scrollTimes.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
            }
            scrollTimes.sort()
            print(String(format: "Tier-0 grammar router (%d runs): median=%.4f ms (0 tokens)", iterations, scrollTimes[scrollTimes.count / 2]))

        case "do", "run":
            let (flags, positional) = parseFlags(filtered)
            let text = positional.joined(separator: " ")
            guard !text.isEmpty else { fputs("Usage: glide do [--mode <m>] [--provider <p>] [--yes] [--practice] <instruction>\n", stderr); exit(1) }
            let mode = flags["mode"].flatMap(DelegationMode.init(rawValue:)) ?? (flags["live"] != nil ? .background : nil)
            // Fast path: delegate to already-warm GlideApp daemon (uses live AXLiveCache, SCStreamCache, and overlay).
            let cfg = await store.loadConfig()
            var rpcParams: [String: AnyCodableValue] = [
                "text": .string(text),
                "practice": .bool(flags["practice"] != nil),
                "autoApprove": .bool(flags["yes"] != nil || flags["y"] != nil),
                "forceVision": .bool(flags["vision"] != nil),
            ]
            if let mode { rpcParams["mode"] = .string(mode.rawValue) }
            if let prov = flags["provider"] { rpcParams["provider"] = .string(prov) }
            if let dResp = DaemonClient.send(DaemonRequest(method: "do", params: rpcParams), socketPath: cfg.socketPath),
               dResp.ok, let resultVal = dResp.result {
                if jsonMode { printJSON(resultVal); return }
                if case .object(let dict) = resultVal, let summary = dict["summary"]?.stringValue {
                    print(summary)
                    if let pending = dict["pendingCommand"]?.stringValue {
                        print("Pending approval: `\(pending)` — run `glide approve '\(pending)'` to execute.")
                    }
                    return
                }
            }
            let res = await engine.run(
                request: text,
                modeOverride: mode,
                providerOverride: flags["provider"],
                practiceMode: flags["practice"] != nil,
                autoApprove: flags["yes"] != nil || flags["y"] != nil,
                forceVision: flags["vision"] != nil
            )
            if jsonMode { printJSON(res); return }
            print("[\(res.tier.label)] \(res.summary)")
            if let pending = res.pendingCommand {
                print("Pending approval: `\(pending)` — run `glide approve '\(pending)'` to execute.")
            }
            print(String(format: "  %.1f ms | tokens: %d in / %d out | image: %@", res.totalMs, res.totalInputTokens, res.totalOutputTokens, res.sentImage ? "yes" : "no"))

        case "approve":
            let cmd = filtered.joined(separator: " ")
            guard !cmd.isEmpty else { exit(1) }
            let cfg = await store.loadConfig()
            if DaemonClient.isReachable(socketPath: cfg.socketPath) {
                var rpcParams: [String: AnyCodableValue] = ["command": .string(cmd)]
                if let uiKey = UIKeyManager.readKey(at: UIKeyManager.keyPath(forSocket: cfg.socketPath)) {
                    rpcParams["uiKey"] = .string(uiKey)
                }
                if let resp = DaemonClient.send(DaemonRequest(method: "approve", params: rpcParams), socketPath: cfg.socketPath) {
                    if jsonMode { printJSON(resp.result ?? .string(resp.error ?? "error")); if !resp.ok { exit(1) }; return }
                    print(resp.ok ? (resp.result.flatMap { if case .object(let d) = $0 { return d["message"]?.stringValue } else { return nil } } ?? "Approved.") : (resp.error ?? "Approval denied."))
                    if !resp.ok { exit(1) }
                    return
                }
            }
            let res = await engine.approveAndExecute(dslLine: cmd)
            if jsonMode { printJSON(res); return }
            print(res.message)

        case "undo", "rewind":
            let cfg = await store.loadConfig()
            if let resp = DaemonClient.send(DaemonRequest(method: "undo"), socketPath: cfg.socketPath),
               resp.ok, case .object(let d) = resp.result, let msg = d["message"]?.stringValue {
                print(msg)
                return
            }
            let msg = await ActionJournal.shared.rewindLastTask()
            print(msg)

        case "watch":
            let text = filtered.joined(separator: " ")
            let cfg = await store.loadConfig()
            if text.isEmpty || text.lowercased() == "cancel" || text.lowercased() == "stop" {
                _ = DaemonClient.send(DaemonRequest(method: "watchers.cancel"), socketPath: cfg.socketPath)
                await MainActor.run { LocalWatcherManager.shared.cancelAll() }
                print("Cancelled active screen watchers.")
                return
            }
            if let resp = DaemonClient.send(DaemonRequest(method: "watch", params: ["text": .string(text)]), socketPath: cfg.socketPath),
               resp.ok, case .object(let d) = resp.result, let summary = d["summary"]?.stringValue {
                print(summary)
                return
            }
            print("Hint: start GlideApp (`open /Applications/Glide.app`) or `glide serve` to run background watchers.")

        case "voice-setup":
            let feature = (filtered.first ?? "").lowercased()
            var cfg = await store.loadConfig()
            switch feature {
            case "silero", "vad":
                print("Downloading Silero CoreML VAD (~2 MB)...")
                let ok = await SileroVADController.shared.downloadAndLoad()
                if ok {
                    cfg.useSileroVAD = true
                    try? await store.saveConfig(cfg)
                    print("Silero VAD ready and enabled in config.")
                } else {
                    fputs("Failed to download Silero VAD.\n", stderr); exit(1)
                }
            case "aec", "localvqe":
                print("Downloading LocalVQE echo cancellation model (~19 MB)...")
                let ok = await SpeechEnhancerController.shared.downloadModelIfNeeded { print("  \($0)") }
                if ok {
                    cfg.useNeuralAEC = true
                    try? await store.saveConfig(cfg)
                    print("LocalVQE neural AEC ready and enabled in config.")
                } else {
                    fputs("Failed to download LocalVQE.\n", stderr); exit(1)
                }
            case "smart-turn", "smartturn":
                print("Downloading Smart Turn v3.2 CoreML (~16 MB, SHA-256 verified)...")
                do {
                    try await SmartTurnController.shared.downloadAndLoad()
                    cfg.useSmartTurn = true
                    try? await store.saveConfig(cfg)
                    print("Smart Turn v3.2 ready and enabled in config.")
                } catch {
                    fputs("Failed to download Smart Turn: \(error.localizedDescription)\n", stderr); exit(1)
                }
            case "voice-id", "voiceid", "speaker":
                guard SpeakerVerifierController.isSupportedOnThisOS else {
                    fputs("Voice ID requires macOS 15 or later.\n", stderr); exit(1)
                }
                print("Downloading WeSpeaker v2 CoreML (~8 MB)...")
                let ok = await SpeakerVerifierController.shared.downloadModelIfNeeded { print("  \($0)") }
                if ok {
                    cfg.useVoiceID = true
                    try? await store.saveConfig(cfg)
                    print("Voice ID model ready and enabled in config.")
                } else {
                    fputs("Failed to download Voice ID model.\n", stderr); exit(1)
                }
            default:
                print("Usage: glide voice-setup <silero|aec|smart-turn|voice-id>")
                print("  silero      Download ~2 MB CoreML Silero VAD")
                print("  aec         Download ~19 MB LocalVQE neural AEC (macOS 14.2+)")
                print("  smart-turn  Download ~16 MB Smart Turn v3.2 prosodic end-of-turn (SHA-256 verified)")
                print("  voice-id    Download ~8 MB WeSpeaker v2 speaker verification (macOS 15+)")
            }

        case "memory":
            let subCmd = filtered.first ?? "list"
            switch subCmd {
            case "list":
                let snap = await store.memory.list()
                if jsonMode { printJSON(snap); return }
                print("Routes (\(snap.routes.count)):")
                for r in snap.routes {
                    print("  \(r.id)  [\(r.appName)] \"\(r.request)\" -> \(r.steps.joined(separator: " ; ")) (x\(r.useCount))")
                }
                print("Lessons (\(snap.lessons.count)):")
                for l in snap.lessons {
                    let fix = l.fix.map { " -> \($0)" } ?? ""
                    print("  \(l.id)  [\(l.appName)] \(l.commandKind) \(l.errorClass.rawValue) x\(l.count)\(fix)")
                }
            case "forget":
                guard let id = filtered.dropFirst().first else { fputs("Usage: glide memory forget <id>\n", stderr); exit(1) }
                await store.memory.forget(id: id)
                print("Removed \(id).")
            case "clear":
                await store.memory.clear()
                print("Cleared route and lesson memory.")
            default:
                fputs("Usage: glide memory [list|forget <id>|clear]\n", stderr)
                exit(1)
            }

        case "ask":
            let (flags, positional) = parseFlags(filtered)
            let q = positional.joined(separator: " ")
            guard !q.isEmpty else { exit(1) }
            let res = await engine.ask(question: q, providerOverride: flags["provider"], forceVision: flags["vision"] != nil)
            if jsonMode { printJSON(res); return }
            print(res.summary)

        case "guide", "point":
            let text = filtered.joined(separator: " ")
            let res = await engine.run(request: text, modeOverride: .guide)
            if jsonMode { printJSON(res); return }
            print(res.summary)

        case "snapshot":
            let ocr = filtered.contains("--ocr")
            let cfg = await store.loadConfig()
            let obs = await engine.perception.observe(config: cfg, includeOCR: ocr, includeImage: false)
            if jsonMode { printJSON(obs.snapshot); return }
            print(obs.snapshot.compactDigest())

        case "tile":
            let layoutStr = filtered.last ?? "left"
            let app = filtered.count >= 2 ? filtered.dropLast().joined(separator: " ") : nil
            guard let layout = WindowTile(rawValue: layoutStr) else {
                fputs("Valid layouts: \(WindowTile.allCases.map(\.rawValue).joined(separator: ", "))\n", stderr)
                exit(1)
            }
            let r = WindowManager.tile(appName: app, layout: layout)
            print(r.message)
            if !r.ok { exit(1) }

        case "numbers":
            let show = filtered.first != "off"
            let resp = await dispatcher.handle(DaemonRequest(method: "numbers", params: ["show": .bool(show)]))
            if jsonMode { printJSON(resp.result); return }
            print(show ? "Numbers overlay shown." : "Numbers overlay hidden.")

        case "notes":
            let action = filtered.first ?? "list"
            switch action {
            case "add" where filtered.count >= 3:
                let app = filtered[1]
                let note = filtered.dropFirst(2).joined(separator: " ")
                _ = try? await store.addAppNote(appName: app, note: note)
                print("Added note for \(app).")
            case "remove" where filtered.count >= 2, "delete" where filtered.count >= 2:
                try? await store.deleteAppNote(idOrApp: filtered[1])
                print("Removed note(s).")
            default:
                let notes = await store.loadAppNotes()
                if notes.isEmpty { print("No app notes.") }
                for n in notes { print("  [\(n.appName)] \(n.note)") }
            }

        case "replay":
            let items = await store.recentTelemetry(limit: 25)
            if jsonMode { printJSON(items); return }
            if items.isEmpty { print("No runs recorded yet."); return }
            print("Tier            | Outcome |   Total | Tokens | Img | Request")
            print(String(repeating: "-", count: 78))
            for r in items {
                let tier = r.tier.label.padding(toLength: 15, withPad: " ", startingAt: 0)
                let out = r.outcome.padding(toLength: 7, withPad: " ", startingAt: 0)
                print(String(format: "%@ | %@ | %6.1fms | %6d | %@ | %@", tier, out, r.totalMs, r.inputTokens + r.outputTokens, r.sentImage ? "yes" : " no", String(r.request.prefix(28))))
            }

        case "stop":
            let cfg = await store.loadConfig()
            _ = DaemonClient.send(DaemonRequest(method: "stop"), socketPath: cfg.socketPath)
            print("Stop signal sent.")

        case "remote":
            await handleRemote(args: filtered, jsonMode: jsonMode, store: store, dispatcher: dispatcher)

        case "rpc":
            let (flags, positional) = parseFlags(filtered)
            guard let method = positional.first else { exit(1) }
            var params: [String: AnyCodableValue] = [:]
            if let raw = flags["params"], let d = raw.data(using: .utf8),
               let obj = try? JSONDecoder().decode([String: AnyCodableValue].self, from: d) {
                params = obj
            }
            let resp = await dispatcher.handle(DaemonRequest(method: method, params: params))
            printJSON(resp)

        default:
            printUsage()
            exit(1)
        }
    }

    static func parseFlags(_ args: [String]) -> (flags: [String: String], positional: [String]) {
        var flags: [String: String] = [:]
        var pos: [String] = []
        var i = 0
        while i < args.count {
            let a = args[i]
            if a.hasPrefix("--") {
                let key = String(a.dropFirst(2))
                if ["yes", "live", "practice", "vision", "ocr", "serve", "unserve", "remote"].contains(key) {
                    flags[key] = "true"
                } else if i + 1 < args.count {
                    flags[key] = args[i + 1]
                    i += 1
                } else {
                    flags[key] = "true"
                }
            } else if a == "-y" {
                flags["y"] = "true"
            } else {
                pos.append(a)
            }
            i += 1
        }
        return (flags, pos)
    }

    static func printJSON<T: Encodable>(_ value: T) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(value), let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    }

    static func handleRemote(args: [String], jsonMode: Bool, store: StateStore, dispatcher: DaemonDispatcher) async {
        let action = args.first ?? "status"
        let tail = Array(args.dropFirst())
        let (flags, _) = parseFlags(tail)
        let cfg = await store.loadConfig()

        func callDaemonOrLocal(_ method: String, params: [String: AnyCodableValue] = [:]) async -> DaemonResponse {
            if let resp = DaemonClient.send(DaemonRequest(method: method, params: params), socketPath: cfg.socketPath) {
                return resp
            }
            return await dispatcher.handle(DaemonRequest(method: method, params: params))
        }

        switch action {
        case "status", "doctor":
            let resp = await callDaemonOrLocal("remote.status")
            if jsonMode { printJSON(resp.result); return }
            let ts = TailscaleHelper.status()
            let power = MacPowerMonitor.shared.snapshot()
            var running = false
            var clients = 0
            if case .object(let root) = resp.result, case .object(let srv) = root["server"] {
                running = srv["running"]?.boolValue ?? false
                clients = srv["connectedClients"]?.intValue ?? 0
            }
            print("Glide Remote (Tailscale / iPhone)")
            print("  Enabled          : \(cfg.remoteEnabled ? "yes" : "no")")
            print("  Listener running : \(running ? "yes (\(clients) client(s))" : "no (start GlideApp or `glide serve --remote`)")")
            print("  Bind address     : \(cfg.remoteBindHost):\(cfg.remotePort) (allowed: \(RemoteAuth.isAllowedBindHost(cfg.remoteBindHost) ? "OK" : "BLOCKED"))")
            print("  Default tier     : \(cfg.remoteDefaultTier) (tiles | video | semantic)")
            print("  Pairing token    : \(RemoteAuth.currentToken() != nil ? "set in Keychain (`glide remote token`)" : "not generated yet")")
            print("  Allowed users    : \(cfg.remoteAllowedUsers.isEmpty ? "any Tailnet peer with token" : cfg.remoteAllowedUsers.joined(separator: ", "))")
            print("Tailscale:")
            print("  CLI installed    : \(ts.installed ? (ts.cliPath ?? "yes") : "no (brew install tailscale)")")
            print("  State            : \(ts.backendState)")
            if let dns = ts.dnsName { print("  MagicDNS         : \(dns)") }
            if let ip = ts.tailnetIP { print("  Tailnet IP       : \(ip)") }
            if let url = ts.httpsURL { print("  PWA HTTPS URL    : \(url) (via `glide remote serve`)") }
            print("macOS Caveats:")
            print("  Availability     : \(power.state.rawValue) — \(power.message)")
            print("  Keep Awake       : \(power.keepAwakeActive ? "ACTIVE" : "idle (auto-activates on connect)")")
            print("  Displays online  : \(power.onlineDisplayCount) (asleep: \(power.displayAsleep ? "yes" : "no"))")
            print("  Screen locked    : \(power.screenLocked ? "YES" : "no")")
            print("  Code signing     : \(power.isAdHocSigned ? "ad-hoc (rebuilds reset TCC; set GLIDE_SIGN_IDENTITY)" : "signed certificate")")
            for hint in power.caveatHints {
                print("  • \(hint)")
            }

        case "enable":
            var params: [String: AnyCodableValue] = [:]
            if let h = flags["host"] { params["host"] = .string(h) }
            if let pStr = flags["port"], let p = Int(pStr) { params["port"] = .int(p) }
            if let t = flags["tier"] { params["tier"] = .string(t) }
            let resp = await callDaemonOrLocal("remote.enable", params: params)
            if !resp.ok {
                fputs("Error: \(resp.error ?? "Failed to enable remote.")\n", stderr)
                exit(1)
            }
            let updated = await store.loadConfig()
            let token = RemoteAuth.getOrCreateToken()
            if flags["serve"] == "true" {
                let s = TailscaleHelper.enableServe(localPort: updated.remotePort)
                if !s.ok { fputs("tailscale serve warning: \(s.output)\n", stderr) }
            }
            if jsonMode { printJSON(resp.result); return }
            let ts = TailscaleHelper.status()
            print("Remote enabled on http://\(updated.remoteBindHost):\(updated.remotePort)")
            if let url = ts.httpsURL { print("Tailscale URL : \(url)") }
            print("Pairing token : \(token)")
            print("Next: run `glide remote serve` (for automatic HTTPS/WSS) and open the URL on iPhone → Add to Home Screen.")

        case "disable":
            _ = await callDaemonOrLocal("remote.disable")
            if flags["unserve"] == "true" {
                let s = TailscaleHelper.disableServe()
                if !s.ok { fputs("tailscale serve warning: \(s.output)\n", stderr) }
            }
            print("Remote disabled.")

        case "token":
            print(RemoteAuth.getOrCreateToken())

        case "rotate":
            let resp = await callDaemonOrLocal("remote.rotate_token")
            if case .object(let obj) = resp.result, let tok = obj["token"]?.stringValue {
                print(tok)
            } else {
                print(RemoteAuth.rotateToken())
            }

        case "url":
            let ts = TailscaleHelper.status()
            if let url = ts.httpsURL {
                print(url)
            } else {
                print("http://\(cfg.remoteBindHost):\(cfg.remotePort)")
            }

        case "serve":
            let s = TailscaleHelper.enableServe(localPort: cfg.remotePort)
            print(s.output)
            if !s.ok { exit(1) }

        case "unserve":
            let s = TailscaleHelper.disableServe()
            print(s.output)
            if !s.ok { exit(1) }

        case "wake":
            let resp = await callDaemonOrLocal("remote.wake")
            print(resp.ok ? "Display wake requested." : "Wake request failed.")

        default:
            print("Usage: glide remote [status|doctor|enable|disable|token|rotate|url|serve|unserve|wake]")
        }
    }

    static func printUsage() {
        print("""
        glide — Fast, token-efficient native macOS desktop agent

        Commands:
          serve                     Start the local Unix-socket daemon
          mcp                       Run the stdio MCP server
          do <instruction>          Run a command (--mode, --provider, --yes, --practice, --vision, --json)
          ask <question>            Ask about the current screen (zero pixels by default)
          guide <target>            Highlight a control without clicking
          approve <dsl-line>        Execute a pending command with stale-target re-check
          undo                      Rewind the last multi-step task (tabs, typed text, prior app)
          watch <condition|cancel>  Start or cancel a zero-token local screen watcher
          snapshot [--ocr]          Print compact numbered AX (+ optional Vision OCR) digest
          numbers [on|off]          Toggle Vimium-style numbered hint overlay
          tile [app] <layout>       Tile window (left, right, top-left, maximize, center, next-display, ...)
          notes [list|add|remove]   Manage per-app private instructions
          memory [list|forget|clear] Inspect or clear learned route & lesson memory
          replay                    Print six-clock timing & token telemetry table
          doctor                    Check macOS permissions, daemon, Ollama, STT, and API keys
          stt-setup [model]         Download & compile FluidAudio ANE model (ultra, phonon2, redux, v2, v3, ja, 110m)
          voice-setup <feature>     Download & enable opt-in voice upgrades (silero, aec, smart-turn, voice-id)
          transcribe <file>         Transcribe a local audio file on the Apple Neural Engine
          demo                      Run offline zero-permission Practice demo
          bench                     Run warm Tier-0 & Practice latency benchmark
          remote <cmd>              Manage Tailscale / iPhone remote mirror (status, enable, disable, token, rotate, serve, doctor)
          stop                      Immediately stop active task
        """)
    }
}
