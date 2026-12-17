import CoreGraphics
import Foundation
import Network

public enum RemoteMirrorTier: String, Codable, Sendable {
    case tiles
    case video
    case semantic
}

public struct RemoteServerStatus: Codable, Sendable {
    public var running: Bool
    public var bindHost: String
    public var port: Int
    public var localURL: String
    public var connectedClients: Int
    public var tokenConfigured: Bool
    public var keepAwakeActive: Bool
    public var macState: MacAvailabilityState
}

/// Optional `Network.framework` (`NWListener`) single-port HTTP + WebSocket server.
/// Strictly binds to `127.0.0.1` / `::1` (for `tailscale serve`) or a Tailscale CGNAT/ULA IP (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`).
/// Serves the embedded iPhone Safari PWA, 3-tier UI mirror (Tile-Diff / VideoToolbox H.264/HEVC / Semantic Tap List),
/// live 16 kHz PCM push-to-talk STT over WebSocket, SafetyGate approvals, and an instant Stop kill switch.
public final class RemoteServer: @unchecked Sendable {
    public enum ServerError: Error, LocalizedError {
        case disallowedBindHost(String)
        case invalidPort(Int)

        public var errorDescription: String? {
            switch self {
            case .disallowedBindHost(let h):
                return "Refused to bind to '\(h)'. Only 127.0.0.1, ::1, or a Tailscale IP (100.64.0.0/10) is allowed."
            case .invalidPort(let p):
                return "Invalid port \(p). Expected 1024...65535."
            }
        }
    }

    private let dispatcher: DaemonDispatcher
    private let sessions = RemoteSessionStore()
    private let powerMonitor: MacPowerMonitor
    private let videoEncoder = VideoToolboxEncoder()
    private let queue = DispatchQueue(label: "dev.glide.remote.net", qos: .userInteractive)
    private let tileEncodeQueue = DispatchQueue(label: "dev.glide.remote.tiles", qos: .userInteractive)
    private let lock = NSLock()
    private var pendingTileFrame: PixelBufferBox?
    private var tileEncodeScheduled = false

    private var listener: NWListener?
    private var bindHost = "127.0.0.1"
    private var port = 7842
    private var overrideToken: String?
    private var clients: [UUID: RemoteWSClient] = [:]
    private var screenSubID: UUID?
    private var powerSubID: UUID?
    private var activeDisplayBounds = ScreenRect(x: 0, y: 0, width: 1440, height: 900)
    private var elementsTimerTask: Task<Void, Never>?
    private var lastElementsFingerprint = ""
    private var activeVideoCodec: RemoteVideoCodec = .h264
    private var activeVideoBitrate: Int = 1_500_000
    private var activeVideoMaxWidth: Int32 = 1280

    public init(dispatcher: DaemonDispatcher, powerMonitor: MacPowerMonitor = .shared, overrideToken: String? = nil) {
        self.dispatcher = dispatcher
        self.powerMonitor = powerMonitor
        self.overrideToken = overrideToken
        self.videoEncoder.setPacketHandler { [weak self] packet in
            self?.broadcastVideoPacket(packet)
        }
    }

    public func status() -> RemoteServerStatus {
        let (running, host, p, count) = lock.withLock { (listener != nil, bindHost, port, clients.count) }
        let snap = powerMonitor.snapshot()
        let tokenSet = (overrideToken != nil) || (RemoteAuth.currentToken() != nil)
        return RemoteServerStatus(
            running: running,
            bindHost: host,
            port: p,
            localURL: "http://\(host):\(p)",
            connectedClients: count,
            tokenConfigured: tokenSet,
            keepAwakeActive: snap.keepAwakeActive,
            macState: snap.state
        )
    }

    public func start(bindHost rawHost: String = "127.0.0.1", port rawPort: Int = 7842) throws {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard RemoteAuth.isAllowedBindHost(trimmed) else {
            throw ServerError.disallowedBindHost(trimmed)
        }
        guard (1024...65535).contains(rawPort), let nwPort = NWEndpoint.Port(rawValue: UInt16(rawPort)) else {
            throw ServerError.invalidPort(rawPort)
        }
        let normalizedHost = trimmed.lowercased() == "localhost" ? "127.0.0.1" : trimmed

        stop()
        if overrideToken == nil {
            _ = RemoteAuth.getOrCreateToken()
        }

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 20
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(normalizedHost), port: nwPort)

        let newListener = try NWListener(using: params)
        newListener.newConnectionHandler = { [weak self] conn in
            self?.handleNewConnection(conn)
        }
        newListener.start(queue: queue)

        lock.withLock {
            listener = newListener
            bindHost = normalizedHost
            port = rawPort
        }

        powerMonitor.startObserving()
        let pID = powerMonitor.addListener { [weak self] snap in
            self?.handlePowerChange(snap)
        }
        lock.withLock { powerSubID = pID }
    }

    public func stop() {
        let (oldListener, oldClients, oldScreenSub, oldPowerSub, oldTimer) = lock.withLock {
            let l = listener; listener = nil
            let c = Array(clients.values); clients.removeAll()
            let s = screenSubID; screenSubID = nil
            let p = powerSubID; powerSubID = nil
            let t = elementsTimerTask; elementsTimerTask = nil
            return (l, c, s, p, t)
        }
        oldTimer?.cancel()
        if let p = oldPowerSub { powerMonitor.removeListener(p) }
        if let s = oldScreenSub { ScreenStreamCache.shared.removeSubscriber(s) }
        videoEncoder.invalidate()
        for client in oldClients { client.close() }
        oldListener?.cancel()
        powerMonitor.setActiveClientCount(0)
        Task { await sessions.revokeAll() }
    }

    public func rotateTokenAndDisconnect() -> String {
        let fresh = RemoteAuth.rotateToken()
        let oldClients = lock.withLock { () -> [RemoteWSClient] in
            let c = Array(clients.values)
            clients.removeAll()
            return c
        }
        for c in oldClients {
            c.sendJSON(["type": "error", "message": "Pairing token rotated."])
            c.close()
        }
        powerMonitor.setActiveClientCount(0)
        Task { await sessions.revokeAll() }
        reconcileCapture()
        return fresh
    }

    // MARK: - Connection lifecycle

    private func handleNewConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        let peerDesc = conn.endpoint.debugDescription
        readHTTPRequest(conn: conn, accumulated: Data(), peer: peerDesc)
    }

    private func readHTTPRequest(conn: NWConnection, accumulated: Data, peer: String) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buffer = accumulated
            if let data, !data.isEmpty {
                buffer.append(data)
            }
            if buffer.count > RemoteHTTPCodec.maxHeaderBytes + RemoteHTTPCodec.maxBodyBytes {
                conn.cancel()
                return
            }
            if let parsed = RemoteHTTPCodec.parse(buffer) {
                let req = parsed.request
                Task {
                    await self.dispatchHTTP(req, conn: conn, peer: peer)
                }
                return
            }
            if isComplete || error != nil {
                conn.cancel()
                return
            }
            self.readHTTPRequest(conn: conn, accumulated: buffer, peer: peer)
        }
    }

    private func expectedPairingToken() -> String {
        overrideToken ?? RemoteAuth.getOrCreateToken()
    }

    private func identity(from req: RemoteHTTPRequest, peer: String) -> RemoteIdentity {
        RemoteIdentity(
            tailscaleLogin: req.header("tailscale-user-login"),
            tailscaleName: req.header("tailscale-user-name"),
            peerDescription: peer
        )
    }

    private func bearerToken(from req: RemoteHTTPRequest) -> String? {
        guard let auth = req.header("authorization") else { return nil }
        if auth.lowercased().hasPrefix("bearer ") {
            return String(auth.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    private func dispatchHTTP(_ req: RemoteHTTPRequest, conn: NWConnection, peer: String) async {
        let cfg = await dispatcher.engine.store.loadConfig()
        let ident = identity(from: req, peer: peer)
        let isHTTPS = (req.header("x-forwarded-proto")?.lowercased() == "https")
        let peerKey = ident.tailscaleLogin ?? peer

        // Public PWA static shell (no screen data, no secrets).
        if req.method == "GET" {
            switch req.path {
            case "/", "/index.html":
                let resp = RemoteHTTPCodec.response(status: 200, contentType: "text/html; charset=utf-8", body: Data(RemotePWA.indexHTML.utf8))
                sendAndClose(conn, resp)
                return
            case "/manifest.webmanifest":
                let resp = RemoteHTTPCodec.response(status: 200, contentType: "application/manifest+json", body: Data(RemotePWA.manifestJSON.utf8))
                sendAndClose(conn, resp)
                return
            case "/icon.svg":
                let resp = RemoteHTTPCodec.response(status: 200, contentType: "image/svg+xml", body: Data(RemotePWA.iconSVG.utf8))
                sendAndClose(conn, resp)
                return
            case "/healthz":
                sendJSONHTTP(conn, status: 200, obj: ["ok": true])
                return
            default:
                break
            }
        }

        if req.method == "GET" && req.path == "/api/me" {
            let cookieOK = await sessions.validateSession(cookieHeader: req.header("cookie"), identity: ident, allowlist: cfg.remoteAllowedUsers)
            var authed = cookieOK
            if authed == nil, let tok = bearerToken(from: req) {
                if case .authorized(let id) = await sessions.authenticate(
                    presentedToken: tok, expectedToken: expectedPairingToken(),
                    identity: ident, allowlist: cfg.remoteAllowedUsers, peerKey: peerKey
                ) {
                    authed = id
                }
            }
            if let authed {
                let snap = powerMonitor.snapshot()
                let ts = TailscaleHelper.status()
                let bodyObj: [String: Any] = [
                    "authenticated": true,
                    "login": authed.tailscaleLogin.map { $0 as Any } ?? NSNull(),
                    "name": authed.tailscaleName.map { $0 as Any } ?? NSNull(),
                    "macState": snap.state.rawValue,
                    "defaultTier": cfg.remoteDefaultTier,
                    "vncURL": ts.vncURL.map { $0 as Any } ?? NSNull(),
                ]
                sendJSONHTTP(conn, status: 200, obj: bodyObj)
            } else {
                sendJSONHTTP(conn, status: 200, obj: ["authenticated": false])
            }
            return
        }

        if req.method == "POST" && req.path == "/api/pair" {
            let bodyJSON = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any]
            let token = (bodyJSON?["token"] as? String) ?? bearerToken(from: req)
            let res = await sessions.authenticate(
                presentedToken: token,
                expectedToken: expectedPairingToken(),
                identity: ident,
                allowlist: cfg.remoteAllowedUsers,
                peerKey: peerKey
            )
            switch res {
            case .authorized(let verified):
                let sid = await sessions.issueSession(for: verified)
                var cookie = "glide_sid=\(sid); HttpOnly; SameSite=Strict; Path=/; Max-Age=43200"
                if isHTTPS { cookie += "; Secure" }
                let pairObj: [String: Any] = ["ok": true, "login": verified.tailscaleLogin.map { $0 as Any } ?? NSNull()]
                let payload = jsonBytes(pairObj)
                let resp = RemoteHTTPCodec.response(status: 200, extraHeaders: [("Set-Cookie", cookie)], body: payload)
                sendAndClose(conn, resp)
            case .unauthorized(let msg):
                sendJSONHTTP(conn, status: 401, obj: ["ok": false, "error": msg])
            case .rateLimited(let secs):
                let payload = jsonBytes(["ok": false, "error": "Too many attempts. Retry in \(secs)s."])
                let resp = RemoteHTTPCodec.response(status: 429, extraHeaders: [("Retry-After", "\(secs)")], body: payload)
                sendAndClose(conn, resp)
            }
            return
        }

        if req.method == "POST" && req.path == "/api/logout" {
            let resp = RemoteHTTPCodec.response(
                status: 200,
                extraHeaders: [("Set-Cookie", "glide_sid=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0")],
                body: jsonBytes(["ok": true])
            )
            sendAndClose(conn, resp)
            return
        }

        if req.method == "GET" && req.path == "/ws" {
            guard req.header("upgrade")?.lowercased() == "websocket",
                  let wsKey = req.header("sec-websocket-key"), !wsKey.isEmpty else {
                sendJSONHTTP(conn, status: 400, obj: ["error": "Expected WebSocket upgrade."])
                return
            }
            var authed = await sessions.validateSession(cookieHeader: req.header("cookie"), identity: ident, allowlist: cfg.remoteAllowedUsers)
            if authed == nil {
                let presented = bearerToken(from: req) ?? req.queryItem("token")
                switch await sessions.authenticate(
                    presentedToken: presented, expectedToken: expectedPairingToken(),
                    identity: ident, allowlist: cfg.remoteAllowedUsers, peerKey: peerKey
                ) {
                case .authorized(let id):
                    authed = id
                case .unauthorized(let msg):
                    sendJSONHTTP(conn, status: 401, obj: ["error": msg])
                    return
                case .rateLimited(let secs):
                    sendJSONHTTP(conn, status: 429, obj: ["error": "Retry in \(secs)s."])
                    return
                }
            }
            guard let verified = authed else {
                sendJSONHTTP(conn, status: 401, obj: ["error": "Unauthorized"])
                return
            }

            let accept = RemoteHTTPCodec.websocketAcceptKey(for: wsKey)
            let upgrade = RemoteHTTPCodec.websocketUpgradeResponse(acceptKey: accept)
            let defaultTier = RemoteMirrorTier(rawValue: cfg.remoteDefaultTier) ?? .tiles
            let snap = powerMonitor.snapshot()
            let initialTier: RemoteMirrorTier = (defaultTier == .semantic || snap.state == .noScreenRecording) ? .semantic : defaultTier

            let client = RemoteWSClient(conn: conn, identity: verified, tier: initialTier)
            client.onText = { [weak self, weak client] text in
                guard let self, let client else { return }
                Task { await self.handleClientText(client, text: text) }
            }
            client.onBinary = { [weak self, weak client] data in
                guard let self, let client else { return }
                self.handleClientBinary(client, data: data)
            }
            client.onClose = { [weak self, id = client.id] in
                self?.removeClient(id: id)
            }

            conn.send(content: upgrade, completion: .contentProcessed { [weak self] err in
                guard let self, err == nil else { conn.cancel(); return }
                self.attachClient(client)
            })
            return
        }

        sendJSONHTTP(conn, status: 404, obj: ["error": "Not found"])
    }

    private func attachClient(_ client: RemoteWSClient) {
        let count: Int = lock.withLock {
            clients[client.id] = client
            return clients.count
        }
        powerMonitor.setActiveClientCount(count)
        client.startReading(on: queue)

        Task {
            let cfg = await dispatcher.engine.store.loadConfig()
            let snap = powerMonitor.snapshot()
            let ts = TailscaleHelper.status()
            let bounds = lock.withLock { activeDisplayBounds }
            let helloObj: [String: Any] = [
                "type": "hello",
                "version": "0.1.0",
                "login": client.identity.tailscaleLogin.map { $0 as Any } ?? NSNull(),
                "name": client.identity.tailscaleName.map { $0 as Any } ?? NSNull(),
                "mode": cfg.delegationMode.rawValue,
                "tier": client.tier.rawValue,
                "power": encodableToJSONObject(snap),
                "vncURL": ts.vncURL.map { $0 as Any } ?? NSNull(),
                "bounds": ["x": bounds.x, "y": bounds.y, "width": bounds.width, "height": bounds.height],
                "sttModel": cfg.sttModel,
            ]
            client.sendJSON(helloObj)
            await pushElements(to: client, force: true)
            reconcileCapture()
        }
    }

    private func removeClient(id: UUID) {
        let count: Int = lock.withLock {
            clients.removeValue(forKey: id)
            return clients.count
        }
        powerMonitor.setActiveClientCount(count)
        reconcileCapture()
    }

    // MARK: - Client message handling

    private func handleClientBinary(_ client: RemoteWSClient, data: Data) {
        guard let first = data.first else { return }
        if first == RemoteBinaryType.clientPCM16.rawValue {
            client.appendPCM16(data.dropFirst())
        }
    }

    private func handleClientText(_ client: RemoteWSClient, text: String) async {
        guard let data = text.data(using: .utf8),
              let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = msg["type"] as? String else { return }

        switch type {
        case "ping":
            client.sendJSON(["type": "pong"])

        case "stop":
            // Instant remote kill switch (always works even when locked or mid-task).
            _ = await dispatcher.handle(DaemonRequest(method: "stop"))
            client.clearPCM()
            client.sendJSON(["type": "status", "message": "Stopped.", "active": false])

        case "wake":
            let ok = powerMonitor.wakeDisplay()
            let snap = powerMonitor.snapshot()
            client.sendJSON(["type": "power", "power": encodableToJSONObject(snap)])
            if ok {
                client.tileEncoder.requestKeyframe()
                videoEncoder.requestKeyframe()
                reconcileCapture()
            }

        case "keep_awake":
            let enabled = (msg["enabled"] as? Bool) ?? false
            powerMonitor.setManualKeepAwake(enabled)
            var cfg = await dispatcher.engine.store.loadConfig()
            cfg.remoteKeepAwake = enabled
            try? await dispatcher.engine.store.saveConfig(cfg)
            client.sendJSON(["type": "power", "power": encodableToJSONObject(powerMonitor.snapshot())])

        case "mode":
            if let tierStr = msg["tier"] as? String, let tier = RemoteMirrorTier(rawValue: tierStr) {
                client.updateTier(
                    tier,
                    maxWidth: (msg["maxWidth"] as? Int).map { max(480, min(1920, $0)) } ?? client.maxWidth
                )
                if tier == .tiles {
                    client.tileEncoder.requestKeyframe()
                } else if tier == .video {
                    if let codecStr = msg["codec"] as? String {
                        lock.withLock { activeVideoCodec = (codecStr == "hevc") ? .hevc : .h264 }
                    }
                    if let br = msg["bitrate"] as? Int {
                        lock.withLock { activeVideoBitrate = max(300_000, min(8_000_000, br)) }
                    }
                    if let mw = msg["maxWidth"] as? Int {
                        lock.withLock { activeVideoMaxWidth = Int32(max(480, min(1920, mw))) }
                    }
                    if let cfgPkt = videoEncoder.cachedConfigPacket() {
                        client.sendBinary(cfgPkt, droppable: false)
                    }
                    videoEncoder.requestKeyframe()
                }
                client.sendJSON(["type": "mode_ack", "tier": tier.rawValue])
                if tier == .semantic {
                    await pushElements(to: client, force: true)
                }
                reconcileCapture()
            }

        case "hints":
            let enabled = (msg["enabled"] as? Bool) ?? false
            client.setHintsEnabled(enabled)
            if enabled { await pushElements(to: client, force: true) }
            reconcileCapture()

        case "keyframe":
            client.tileEncoder.requestKeyframe()
            videoEncoder.requestKeyframe()
            if client.tier == .tiles,
               let box = ScreenStreamCache.shared.latestPixelBufferBox(for: CGMainDisplayID(), maxAge: 2.0) {
                tileEncodeQueue.async { [weak client] in
                    guard let client else { return }
                    if let pkt = client.tileEncoder.encode(pixelBuffer: box.buffer, maxWidth: client.maxWidth, dirtyRects: nil) {
                        client.sendBinary(pkt, droppable: false)
                    }
                }
            }

        case "refresh_elements":
            await pushElements(to: client, force: true)

        case "tap":
            guard !rejectIfLocked(client) else { return }
            guard let nx = msg["nx"] as? Double, let ny = msg["ny"] as? Double else { return }
            let clicks = max(1, min(3, (msg["clicks"] as? Int) ?? 1))
            let button = (msg["button"] as? String) == "right" ? "right" : "left"
            let bounds = lock.withLock { activeDisplayBounds }
            let x = bounds.x + max(0, min(1, nx)) * bounds.width
            let y = bounds.y + max(0, min(1, ny)) * bounds.height
            let mode = (msg["mode"] as? String).flatMap(DelegationMode.init(rawValue:)) ?? .drive
            let res = await dispatcher.engine.executeDirect(.clickPoint(x: x, y: y, clicks: clicks, button: button), modeOverride: mode)
            sendRunResult(res, to: client)
            await pushElements(to: client, force: true)

        case "scroll":
            guard !rejectIfLocked(client) else { return }
            let dx = (msg["dx"] as? Double) ?? 0
            let dy = (msg["dy"] as? Double) ?? 0
            if let nx = msg["nx"] as? Double, let ny = msg["ny"] as? Double {
                let bounds = lock.withLock { activeDisplayBounds }
                let x = bounds.x + max(0, min(1, nx)) * bounds.width
                let y = bounds.y + max(0, min(1, ny)) * bounds.height
                _ = await dispatcher.engine.executeDirect(.move(x: x, y: y), modeOverride: .drive)
            }
            let dir: ScrollDirection
            let mag: Int
            if abs(dy) >= abs(dx) {
                dir = dy >= 0 ? .down : .up
                mag = max(1, min(12, Int(abs(dy).rounded())))
            } else {
                dir = dx >= 0 ? .right : .left
                mag = max(1, min(12, Int(abs(dx).rounded())))
            }
            _ = await dispatcher.engine.executeDirect(.scroll(direction: dir, amount: mag), modeOverride: .drive)

        case "click_index":
            guard !rejectIfLocked(client) else { return }
            guard let idx = msg["index"] as? Int else { return }
            let mode = (msg["mode"] as? String).flatMap(DelegationMode.init(rawValue:))
            let res = await dispatcher.engine.run(request: "click #\(idx)", modeOverride: mode, autoApprove: false)
            sendRunResult(res, to: client)
            await pushElements(to: client, force: true)

        case "do":
            guard !rejectIfLocked(client) else { return }
            guard let cmdText = msg["text"] as? String, !cmdText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let mode = (msg["mode"] as? String).flatMap(DelegationMode.init(rawValue:))
            client.sendJSON(["type": "status", "message": "Running…", "active": true])
            let res = await dispatcher.engine.run(request: cmdText, modeOverride: mode, autoApprove: false)
            sendRunResult(res, to: client)
            client.sendJSON(["type": "status", "message": "", "active": false])
            await pushElements(to: client, force: true)

        case "approve":
            guard !rejectIfLocked(client) else { return }
            guard let cmd = msg["command"] as? String, !cmd.isEmpty else { return }
            let step = await dispatcher.engine.approveAndExecute(dslLine: cmd)
            client.sendJSON([
                "type": "result",
                "request": cmd,
                "tier": step.tier.label,
                "summary": step.message,
                "ok": step.ok,
                "totalMs": step.latencyMs,
                "tokens": 0,
            ])
            await pushElements(to: client, force: true)

        case "deny":
            let halted = await dispatcher.engine.safety.recordDenial()
            client.sendJSON([
                "type": "status",
                "message": halted ? "Denied (halted after 3 denials)." : "Action denied.",
                "active": false,
            ])

        case "audio_start":
            client.clearPCM()
            client.sendJSON(["type": "status", "message": "Listening…", "active": true])

        case "audio_end":
            let samples = client.drainPCMAsFloat()
            guard samples.count >= 1600 else { // < 0.1 s
                client.sendJSON(["type": "status", "message": "", "active": false])
                return
            }
            guard !rejectIfLocked(client) else { return }
            client.sendJSON(["type": "status", "message": "Transcribing on ANE…", "active": true])
            let cfg = await dispatcher.engine.store.loadConfig()
            let model = FluidSTTModel(rawValue: cfg.sttModel) ?? .ultra
            do {
                let stt = try await FluidAudioSTT.shared.transcribe(samples16k: samples, model: model)
                client.sendJSON(["type": "transcript", "text": stt.text, "sttMs": stt.latencyMs])
                if !stt.text.isEmpty {
                    let res = await dispatcher.engine.run(request: stt.text, autoApprove: false)
                    sendRunResult(res, to: client)
                    await pushElements(to: client, force: true)
                }
            } catch {
                client.sendJSON(["type": "error", "message": "STT failed: \(error.localizedDescription)"])
            }
            client.sendJSON(["type": "status", "message": "", "active": false])

        default:
            break
        }
    }

    private func rejectIfLocked(_ client: RemoteWSClient) -> Bool {
        let snap = powerMonitor.snapshot()
        if snap.screenLocked || !snap.onConsole {
            client.sendJSON(["type": "power", "power": encodableToJSONObject(snap)])
            client.sendJSON(["type": "error", "message": "Mac is locked. Unlock via Apple Screen Sharing (vnc://) first."])
            return true
        }
        return false
    }

    private func sendRunResult(_ res: AgentRunResponse, to client: RemoteWSClient) {
        var obj: [String: Any] = [
            "type": "result",
            "request": res.request,
            "tier": res.tier.label,
            "summary": res.summary,
            "ok": res.steps.allSatisfy(\.ok) || res.pendingCommand != nil,
            "totalMs": res.totalMs,
            "tokens": res.totalInputTokens + res.totalOutputTokens,
        ]
        if let pending = res.pendingCommand {
            obj["pendingCommand"] = pending
            obj["pendingReason"] = res.pendingReason ?? "Requires confirmation."
        }
        client.sendJSON(obj)
    }

    // MARK: - Mirror stream & power coordination

    private func handlePowerChange(_ snap: MacPowerSnapshot) {
        let all = lock.withLock { Array(clients.values) }
        let payload: [String: Any] = ["type": "power", "power": encodableToJSONObject(snap)]
        for c in all { c.sendJSON(payload) }

        if snap.state == .locked || snap.state == .displayAsleep || snap.state == .noDisplay {
            Task { await ScreenStreamCache.shared.stop() }
            videoEncoder.invalidate()
        } else if snap.state == .awake {
            for c in all { c.tileEncoder.requestKeyframe() }
            videoEncoder.requestKeyframe()
            reconcileCapture()
        }
    }

    private func reconcileCapture() {
        let (all, hasSub, hasTimer) = lock.withLock {
            (Array(clients.values), screenSubID != nil, elementsTimerTask != nil)
        }
        let needsTiles = all.contains { $0.tier == .tiles }
        let needsVideo = all.contains { $0.tier == .video }
        let needsPixels = needsTiles || needsVideo
        let needsElements = all.contains { $0.tier == .semantic || $0.hintsEnabled }
        let snap = powerMonitor.snapshot()

        if needsPixels && snap.state == .awake {
            if !hasSub {
                let id = ScreenStreamCache.shared.addSubscriber { [weak self] pxBox in
                    self?.handleCapturedFrame(pxBox)
                }
                lock.withLock { screenSubID = id }
            }
            let targetFPS: Int32 = needsVideo ? 30 : 10
            Task {
                let cfg = await dispatcher.engine.store.loadConfig()
                if let bounds = try? await ScreenCapturer.startActiveDisplayStream(
                    excludedBundleIDs: cfg.excludedBundleIDs,
                    fps: targetFPS,
                    showsCursor: true
                ) {
                    lock.withLock { activeDisplayBounds = bounds }
                }
            }
        } else {
            if hasSub, let id = lock.withLock({ () -> UUID? in let s = screenSubID; screenSubID = nil; return s }) {
                ScreenStreamCache.shared.removeSubscriber(id)
            }
            if !needsVideo { videoEncoder.invalidate() }
        }

        if needsElements && !hasTimer {
            let task = Task.detached(priority: .utility) { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(700))
                    await self?.broadcastElementsIfChanged()
                }
            }
            lock.withLock { elementsTimerTask = task }
        } else if !needsElements && hasTimer {
            let old = lock.withLock { () -> Task<Void, Never>? in let t = elementsTimerTask; elementsTimerTask = nil; return t }
            old?.cancel()
        }
    }

    private func handleCapturedFrame(_ pixelBuffer: PixelBufferBox) {
        let (hasClients, anyTiles, anyVideo, codec, bitrate, vidMaxW) = lock.withLock {
            activeDisplayBounds = pixelBuffer.displayBounds
            var tiles = false
            var video = false
            for c in clients.values {
                if c.tier == .tiles { tiles = true }
                else if c.tier == .video { video = true }
            }
            return (!clients.isEmpty, tiles, video, activeVideoCodec, activeVideoBitrate, activeVideoMaxWidth)
        }
        guard hasClients else { return }

        if anyTiles {
            // Single-slot conflation: keep only the latest damaged frame so SCStream's sampleQueue never stalls.
            let shouldSchedule: Bool = lock.withLock {
                pendingTileFrame = pixelBuffer
                if tileEncodeScheduled { return false }
                tileEncodeScheduled = true
                return true
            }
            if shouldSchedule {
                tileEncodeQueue.async { [weak self] in
                    self?.drainPendingTileFrame()
                }
            }
        }

        if anyVideo {
            videoEncoder.encode(
                pixelBuffer: pixelBuffer.buffer,
                pts: pixelBuffer.pts,
                maxWidth: vidMaxW,
                fps: 30,
                bitrate: bitrate,
                codec: codec
            )
        }
    }

    private func drainPendingTileFrame() {
        while true {
            let next: (PixelBufferBox?, [RemoteWSClient]) = lock.withLock {
                guard let frame = pendingTileFrame else {
                    tileEncodeScheduled = false
                    return (nil, [])
                }
                pendingTileFrame = nil
                let tileClients = clients.values.filter { $0.tier == .tiles }
                return (frame, tileClients)
            }
            guard let box = next.0 else { return }
            for c in next.1 {
                guard c.canAcceptMediaFrame else {
                    c.tileEncoder.requestKeyframe()
                    continue
                }
                if let pkt = c.tileEncoder.encode(
                    pixelBuffer: box.buffer,
                    maxWidth: c.maxWidth,
                    dirtyRects: box.dirtyRects
                ) {
                    c.sendBinary(pkt, droppable: true)
                }
            }
        }
    }

    private func broadcastVideoPacket(_ packet: Data) {
        let isConfigOrKey = (packet.first == RemoteBinaryType.videoConfig.rawValue)
            || (packet.first == RemoteBinaryType.videoChunk.rawValue && packet.count > 1 && (packet[1] & 0x01) != 0)
        let all = lock.withLock { Array(clients.values) }
        for c in all where c.tier == .video {
            if !isConfigOrKey && !c.canAcceptMediaFrame {
                videoEncoder.requestKeyframe()
                continue
            }
            c.sendBinary(packet, droppable: !isConfigOrKey)
        }
    }

    private func broadcastElementsIfChanged() async {
        let targets = lock.withLock { clients.values.filter { $0.tier == .semantic || $0.hintsEnabled } }
        guard !targets.isEmpty else { return }
        let snap = powerMonitor.snapshot()
        guard !snap.screenLocked else { return }
        let cfg = await dispatcher.engine.store.loadConfig()
        let obs = await dispatcher.engine.perception.observe(config: cfg, includeOCR: false, includeImage: false)
        let fp = "\(obs.snapshot.pid)|\(obs.snapshot.windowTitle)|\(obs.snapshot.elements.prefix(80).map(\.fingerprint).joined(separator: ","))"
        let changed: Bool = lock.withLock {
            if fp == lastElementsFingerprint { return false }
            lastElementsFingerprint = fp
            return true
        }
        guard changed else { return }
        let payload = buildElementsPayload(obs.snapshot)
        for c in targets { c.sendJSON(payload) }
    }

    private func pushElements(to client: RemoteWSClient, force: Bool) async {
        let snap = powerMonitor.snapshot()
        guard !snap.screenLocked else { return }
        let cfg = await dispatcher.engine.store.loadConfig()
        let obs = await dispatcher.engine.perception.observe(config: cfg, includeOCR: false, includeImage: false)
        if !force {
            let fp = "\(obs.snapshot.pid)|\(obs.snapshot.windowTitle)|\(obs.snapshot.elements.count)"
            let same = lock.withLock { fp == lastElementsFingerprint }
            if same { return }
        }
        client.sendJSON(buildElementsPayload(obs.snapshot))
    }

    private func buildElementsPayload(_ snapshot: ScreenSnapshot) -> [String: Any] {
        let b = snapshot.displayBounds
        lock.withLock {
            if !b.isEmpty { activeDisplayBounds = b }
        }
        let bw = max(1.0, b.width)
        let bh = max(1.0, b.height)
        let items: [[String: Any]] = snapshot.elements.prefix(100).map { el in
            var dict: [String: Any] = [
                "i": el.index,
                "r": el.compactRole,
                "l": String(el.label.prefix(80)),
                "nx": (el.frame.x - b.x) / bw,
                "ny": (el.frame.y - b.y) / bh,
                "nw": el.frame.width / bw,
                "nh": el.frame.height / bh,
                "en": el.isEnabled,
                "f": el.isFocused,
                "sec": el.isSecure,
            ]
            if !el.isSecure, let v = el.value, !v.isEmpty {
                dict["v"] = String(v.prefix(64))
            }
            return dict
        }
        return [
            "type": "elements",
            "appName": snapshot.appName,
            "windowTitle": snapshot.windowTitle,
            "bounds": ["x": b.x, "y": b.y, "width": b.width, "height": b.height],
            "elements": items,
        ]
    }

    // MARK: - HTTP helpers

    private func jsonBytes(_ obj: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    }

    private func encodableToJSONObject<T: Encodable>(_ value: T) -> Any {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        guard let d = try? enc.encode(value),
              let obj = try? JSONSerialization.jsonObject(with: d) else { return [:] }
        return obj
    }

    private func sendJSONHTTP(_ conn: NWConnection, status: Int, obj: Any) {
        let resp = RemoteHTTPCodec.response(status: status, body: jsonBytes(obj))
        sendAndClose(conn, resp)
    }

    private func sendAndClose(_ conn: NWConnection, _ data: Data) {
        conn.send(content: data, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}

private final class RemoteWSClient: @unchecked Sendable {
    let id = UUID()
    let conn: NWConnection
    let identity: RemoteIdentity
    let tileEncoder = TileDiffEncoder()

    private let lock = NSLock()
    private var _tier: RemoteMirrorTier
    private var _maxWidth: Int = 1280
    private var _hintsEnabled = false
    private var _inFlightMedia = 0
    private var _closed = false
    private var rxBuffer = Data()
    private var pcmBuffer = Data()
    private static let maxPCMBytes = 16_000 * 2 * 30 // 30 seconds @ 16 kHz Int16 mono

    var onText: (@Sendable (String) -> Void)?
    var onBinary: (@Sendable (Data) -> Void)?
    var onClose: (@Sendable () -> Void)?

    init(conn: NWConnection, identity: RemoteIdentity, tier: RemoteMirrorTier) {
        self.conn = conn
        self.identity = identity
        self._tier = tier
    }

    var tier: RemoteMirrorTier { lock.withLock { _tier } }
    var maxWidth: Int { lock.withLock { _maxWidth } }
    var hintsEnabled: Bool { lock.withLock { _hintsEnabled } }
    var canAcceptMediaFrame: Bool { lock.withLock { !_closed && _inFlightMedia < 3 } }

    func updateTier(_ tier: RemoteMirrorTier, maxWidth: Int) {
        lock.withLock {
            _tier = tier
            _maxWidth = maxWidth
        }
    }

    func setHintsEnabled(_ enabled: Bool) {
        lock.withLock { _hintsEnabled = enabled }
    }

    func appendPCM16(_ slice: Data.SubSequence) {
        lock.withLock {
            let room = Self.maxPCMBytes - pcmBuffer.count
            if room > 0 {
                pcmBuffer.append(contentsOf: slice.prefix(room))
            }
        }
    }

    func clearPCM() {
        lock.withLock { pcmBuffer.removeAll(keepingCapacity: true) }
    }

    func drainPCMAsFloat() -> [Float] {
        let raw = lock.withLock { () -> Data in
            let copy = pcmBuffer
            pcmBuffer.removeAll(keepingCapacity: true)
            return copy
        }
        let sampleCount = raw.count / 2
        guard sampleCount > 0 else { return [] }
        var out = [Float](repeating: 0, count: sampleCount)
        raw.withUnsafeBytes { ptr in
            let i16 = ptr.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                out[i] = Float(Int16(littleEndian: i16[i])) / 32768.0
            }
        }
        return out
    }

    func startReading(on queue: DispatchQueue) {
        conn.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.close() }
            if case .cancelled = state { self?.close() }
        }
        readLoop(on: queue)
    }

    private func readLoop(on queue: DispatchQueue) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                var frames: [RemoteWSFrame] = []
                var invalid = false
                self.lock.withLock {
                    self.rxBuffer.append(data)
                    while true {
                        switch RemoteWSCodec.decode(&self.rxBuffer) {
                        case .frame(let f): frames.append(f)
                        case .incomplete: return
                        case .invalid: invalid = true; return
                        }
                    }
                }
                if invalid {
                    self.close()
                    return
                }
                for f in frames {
                    switch f.opcode {
                    case .text:
                        if let s = String(data: f.payload, encoding: .utf8) { self.onText?(s) }
                    case .binary:
                        self.onBinary?(f.payload)
                    case .ping:
                        self.sendRaw(RemoteWSCodec.encode(opcode: .pong, payload: f.payload), isMedia: false)
                    case .close:
                        self.sendRaw(RemoteWSCodec.encode(opcode: .close), isMedia: false)
                        self.close()
                        return
                    case .pong, .continuation:
                        break
                    }
                }
            }
            if isComplete || error != nil {
                self.close()
                return
            }
            self.readLoop(on: queue)
        }
    }

    func sendJSON(_ obj: Any) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        sendRaw(RemoteWSCodec.encode(opcode: .text, payload: data), isMedia: false)
    }

    func sendBinary(_ payload: Data, droppable: Bool) {
        sendRaw(RemoteWSCodec.encode(opcode: .binary, payload: payload), isMedia: droppable)
    }

    private func sendRaw(_ frame: Data, isMedia: Bool) {
        let shouldSend: Bool = lock.withLock {
            guard !_closed else { return false }
            if isMedia { _inFlightMedia += 1 }
            return true
        }
        guard shouldSend else { return }
        conn.send(content: frame, completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            if isMedia {
                self.lock.withLock { self._inFlightMedia = max(0, self._inFlightMedia - 1) }
            }
            if err != nil { self.close() }
        })
    }

    func close() {
        let cb: (@Sendable () -> Void)? = lock.withLock {
            guard !_closed else { return nil }
            _closed = true
            let c = onClose
            onClose = nil
            return c
        }
        conn.cancel()
        cb?()
    }
}
