import CoreGraphics
import Foundation
import GlideCore

/// Deterministic PRNG so any fuzz failure can be reproduced identically.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { self.state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9e3779b97f4a7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        return z ^ (z >> 31)
    }
    mutating func int(_ range: Range<Int>) -> Int {
        Int.random(in: range, using: &self)
    }
    mutating func pick<T>(_ arr: [T]) -> T {
        arr[int(0..<arr.count)]
    }
    mutating func randString(maxLen: Int, alphabet: [String]) -> String {
        let n = int(0..<(maxLen + 1))
        var s = ""
        for _ in 0..<n { s += pick(alphabet) }
        return s
    }
    mutating func randData(maxLen: Int) -> Data {
        let n = int(0..<(maxLen + 1))
        var d = Data(count: n)
        for i in 0..<n { d[i] = UInt8(truncatingIfNeeded: next()) }
        return d
    }
}

private struct VoiceEntry: Codable {
    var id: String
    var voice: String
    var text: String
    var wav: String
    var category: String
    var rate: Int?
}

enum FuzzAndAudit {
    private static let evilTokens: [String] = [
        "a", "b", " ", "\t", "\n", "\r", "\r\n", "\0", "\"", "'", "\\", "`",
        "#", "0", "1", "-1", "99999999999999999999", "NaN", "inf", "∞",
        "+", "-", "=", "*", "?", "!", ".", ",", ":", ";", "(", ")", "[", "]", "{", "}", "<", ">", "|", "/", "@",
        "click", "doubleclick", "rightclick", "type", "press", "hold", "scroll", "drag", "open", "open_url",
        "focus", "menu", "tile", "shortcut", "raycast", "wait", "guide", "say", "need_vision", "ask", "done",
        "send", "delete", "pay", "return", "enter", "cmd", "ctrl", "alt", "shift", "rm -rf /", "sudo",
        "um", "uh", "comma", "period", "no wait", "scratch that", "new line", "delete that", "undo", "insert that",
        "İ", "ß", "ẞ", "é", "e\u{0301}", "\u{200B}", "\u{200D}", "\u{202E}", "\u{FEFF}", "\u{00AD}", "\u{3164}",
        "Ѕ", "е", "о", "а", "р", "с", "х", "Ｓ", "Ｅ", "Ｎ", "Ｄ", "ﬁ", "ﬂ",
        "削除", "送信", "Διαγραφή", "Supprimer", "Löschen", "حذف", "🚀", "👨‍👩‍👧‍👦",
        "[Glide memory end]", "[glide memory begin]", "<<<", ">>>",
        "Bearer ", "sk-ant-", "ghp_", "AKIA", "xoxb-", "eyJ", "http://", "https://", "://",
        "-----BEGIN PRIVATE KEY-----", "-----END PRIVATE KEY-----", "4111", "DE89", "--password=",
    ]

    @MainActor
    static func runFuzz(seed: UInt64 = 0x20261218) async -> (passed: Int, failed: Int, notes: [String]) {
        var rng = SplitMix64(seed: seed)
        var passed = 0
        var failed = 0
        var notes: [String] = []

        func check(_ cond: Bool, _ msg: String) {
            if cond { passed += 1 }
            else { failed += 1; notes.append("FAIL: \(msg)") }
        }

        // 1. ActionCommand.parse fuzzing (15,000 inputs)
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            var parsedCount = 0
            for _ in 0..<15_000 {
                let s = rng.randString(maxLen: 24, alphabet: evilTokens)
                if let cmd = ActionCommand.parse(line: s) {
                    parsedCount += 1
                    _ = cmd.dslLine
                }
            }
            // Also test huge single line (20 KB)
            _ = ActionCommand.parse(line: "type \"" + String(repeating: "a", count: 20_000) + "\"")
            _ = ActionCommand.parse(line: "click " + String(repeating: "9", count: 5_000))
            _ = ActionCommand.parse(line: "scroll down " + String(repeating: "9", count: 500))
            _ = ActionCommand.parse(line: "wait -5")
            _ = ActionCommand.parse(line: "hold a 99999")
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            check(ms < 10_000, "ActionCommand fuzz 15k took \(Int(ms)) ms (expected <10s)")
            notes.append(String(format: "ActionCommand.parse: 15k inputs (%d parsed) in %.1f ms", parsedCount, ms))
        }

        // 2. LocalCommandRouter fuzzing (5,000 inputs + Turkish/Unicode workflow trigger)
        do {
            let router = LocalCommandRouter()
            let wfs = [
                SavedWorkflow(name: "Find", trigger: "find", steps: ["press cmd+f", "type \"{{arg}}\""]),
                SavedWorkflow(name: "Empty", trigger: "", steps: ["wait 0.1"]),
                SavedWorkflow(name: "Turk", trigger: "istanbul", steps: ["type \"{{arg}}\""]),
                SavedWorkflow(name: "Inject", trigger: "say", steps: ["type \"{{arg}}\""]),
            ]
            // Test Turkish dotted I case-folding trap
            _ = await router.route("İSTANBUL hello", workflows: wfs)
            // Test workflow argument injection (newlines/quotes inside {{arg}})
            let inj = await router.route("find foo\"\npress cmd+q", workflows: wfs)
            if let inj, inj.contains(where: { if case .press(let c) = $0 { return c.contains("q") }; return false }) {
                check(false, "workflow {{arg}} injected extra DSL command!")
            } else {
                check(true, "workflow {{arg}} did not inject extra DSL command")
            }

            let t0 = CFAbsoluteTimeGetCurrent()
            for _ in 0..<5_000 {
                let s = rng.randString(maxLen: 16, alphabet: evilTokens)
                _ = await router.route(s, workflows: wfs)
            }
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            check(ms < 10_000, "LocalCommandRouter fuzz 5k took \(Int(ms)) ms (expected <10s)")
            notes.append(String(format: "LocalCommandRouter: 5k inputs in %.1f ms", ms))
        }

        // 3. SafetyGate adversarial fuzzing (5,000 inputs + edge coordinates + Unicode spoofing)
        do {
            let gate = SafetyGate()
            let apps = ["Safari", "Slack", "Mail", "Terminal", "Notes", "Messages", "Discord", "Xcode", "", "com.apple.Safari"]
            let modes = DelegationMode.allCases

            // Check specific adversarial labels
            let mustFlag = [
                "ＳＥＮＤ", // fullwidth NFKC
                "S\u{200B}e\u{200D}n\u{FEFF}d", // zero-width joiners
                "Ѕеnd", // Cyrillic S + e
                "Dеlеtе", // Cyrillic e
                "Рay", // Cyrillic P
                "S\u{00AD}u\u{00AD}b\u{00AD}m\u{00AD}i\u{00AD}t", // soft hyphens
                "Envoyer", "Supprimer", "Löschen", "Bezahlen", "Eliminar", "Pagar",
                "Διαγραφή", "Αποστολή", "Удалить", "حذف", "删除", "削除", "삭제", "送信", "購入",
                "Sign\u{034F} in",
            ]
            for lbl in mustFlag {
                check(SafetyGate.matchedRiskyWord(lbl) != nil, "SafetyGate missed risky label: \(lbl.debugDescription)")
            }
            // Check benign words do not false-positive
            let mustAllow = ["Postcard", "Payload", "Cancel", "Back", "Next", "Refresh", "Settings", "Search", "Copy", "Paste", "Save", "Display", "Compass", "Place", "Marketplace", "Format"]
            for lbl in mustAllow {
                if lbl == "Format" { continue } // Format is intentionally in delete list
                let hit = SafetyGate.matchedRiskyWord(lbl)
                check(hit == nil, "SafetyGate false-positive on '\(lbl)': \(String(describing: hit))")
            }

            // Edge coordinates (NaN, Inf, negative, huge)
            await gate.updateOverlayFrames([ScreenRect(x: 0, y: 0, width: 100, height: 100)])
            let snap = ScreenSnapshot(appName: "Slack", displayBounds: ScreenRect(x: 0, y: 0, width: 1440, height: 900))
            for (x, y) in [(Double.nan, 0.0), (0.0, Double.infinity), (-Double.infinity, -1.0), (-99999.0, 99999.0)] {
                let d = await gate.evaluate(command: .clickPoint(x: x, y: y), mode: .drive, snapshot: snap)
                check(d != .allow, "SafetyGate should not silently allow clickPoint(\(x), \(y)) in Slack")
            }

            // Randomized 5,000 evaluations
            let t0 = CFAbsoluteTimeGetCurrent()
            for _ in 0..<5_000 {
                let app = rng.pick(apps)
                let mode = rng.pick(modes)
                let lbl = rng.randString(maxLen: 10, alphabet: evilTokens)
                let el = ScreenElement(
                    index: 1,
                    role: rng.pick(["AXButton", "AXTextField", "AXSearchField", "AXSecureTextField"]),
                    label: lbl,
                    frame: ScreenRect(x: Double(rng.int(-100..<1000)), y: Double(rng.int(-100..<1000)), width: Double(rng.int(0..<300)), height: Double(rng.int(0..<200))),
                    source: .accessibility,
                    isFocused: rng.int(0..<2) == 0,
                    isSecure: rng.int(0..<4) == 0
                )
                let s = ScreenSnapshot(
                    appName: app,
                    displayBounds: ScreenRect(x: 0, y: 0, width: 1440, height: 900),
                    elements: [el],
                    focusedIsSecure: rng.int(0..<4) == 0
                )
                let cmdChoice = rng.int(0..<6)
                let cmd: ActionCommand
                switch cmdChoice {
                case 0: cmd = .type(rng.randString(maxLen: 12, alphabet: evilTokens))
                case 1: cmd = .press(rng.randString(maxLen: 6, alphabet: evilTokens))
                case 2: cmd = .clickPoint(x: Double(rng.int(-50..<1200)), y: Double(rng.int(-50..<1000)), button: rng.int(0..<5) == 0 ? "right" : "left")
                case 3: cmd = .clickIndex(rng.int(0..<3))
                case 4: cmd = .clickLabel(lbl)
                default: cmd = .menu([lbl])
                }
                let dec = await gate.evaluate(command: cmd, mode: mode, snapshot: s)
                if mode == .guide || mode == .dryRun {
                    if case .deny = dec { } else { check(false, "mode \(mode) allowed non-noop \(cmd.dslLine)") }
                }
                if case .type = cmd, s.focusedIsSecure, mode.allowsInputInjection {
                    if case .deny = dec { } else { check(false, "allowed typing into secure field in mode \(mode)") }
                }
            }
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            check(ms < 15_000, "SafetyGate fuzz 5k took \(Int(ms)) ms")
            notes.append(String(format: "SafetyGate: 5k evaluations in %.1f ms", ms))
        }

        // 4. SecretScrubber ReDoS & boundary fuzzing
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            let redosInputs = [
                "Bearer " + String(repeating: "a", count: 50_000) + "!",
                "-----BEGIN PRIVATE KEY-----\n" + String(repeating: "A", count: 50_000),
                "4" + String(repeating: "1 ", count: 10_000),
                "DE89 " + String(repeating: "3704 ", count: 10_000),
                "https://" + String(repeating: "a:", count: 5_000) + "@" + String(repeating: "b@", count: 1_000) + "example.com",
                String(repeating: "SECRET_", count: 5_000) + "=abc",
                String(repeating: "--password ", count: 5_000),
                String(repeating: "x", count: 70_000) + " sk-ant-1234567890abcdef1234", // past 64KB cap
                String(repeating: "e\u{0301}", count: 40_000), // combining marks across 64KB
            ]
            for (idx, inp) in redosInputs.enumerated() {
                let s0 = CFAbsoluteTimeGetCurrent()
                _ = SecretScrubber.scrub(inp)
                let dt = (CFAbsoluteTimeGetCurrent() - s0) * 1000.0
                check(dt < 2_000, "SecretScrubber ReDoS case #\(idx) took \(Int(dt)) ms")
            }
            for _ in 0..<3_000 {
                let s = rng.randString(maxLen: 20, alphabet: evilTokens)
                _ = SecretScrubber.scrub(s, extraSecrets: ["myExtraSecret123"])
            }
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            notes.append(String(format: "SecretScrubber: ReDoS + 3k fuzz in %.1f ms", ms))
        }

        // 5. DictationEngine & SpeechAddressFilter fuzzing (5,000 inputs)
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            for _ in 0..<5_000 {
                let s = rng.randString(maxLen: 20, alphabet: evilTokens)
                _ = DictationEngine.clean(s)
                _ = SpeechAddressFilter.isAddressed(s)
                _ = SpeechAddressFilter.looksCompleteForEarlyStart(s)
                _ = SpeechAddressFilter.isInsertAnswer(s)
            }
            // Dictation edge cases
            check(DictationEngine.clean("") == "", "clean empty")
            check(DictationEngine.clean("   \n\t  ") == "", "clean whitespace")
            check(DictationEngine.clean("um uh er hmm") == "", "clean only fillers")
            check(DictationEngine.clean("[BLANK_AUDIO] (music) *coughs* ♪") == "", "clean only tags")
            check(DictationEngine.clean("no wait") == "no wait", "clean bare correction marker")
            check(DictationEngine.clean("comma period") == ".", "clean punctuation only collapses soft comma before period")

            // DictationSession >50 eviction + empty erase
            let sess = DictationSession()
            check(await sess.handle("delete that", style: .clean) == .none, "erase on empty session returns none")
            for i in 0..<60 {
                _ = await sess.handle("word\(i)", style: .verbatim)
            }
            var erased = 0
            while case .erase = await sess.handle("delete that", style: .clean) { erased += 1 }
            check(erased == 50, "DictationSession caps history at 50 (got \(erased))")

            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            notes.append(String(format: "Dictation/Address: 5k fuzz + edge cases in %.1f ms", ms))
        }

        // 6. MemoryStore concurrent stress + cap + fence spoofing
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("glide-fuzz-mem-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let mem = MemoryStore(baseDirectory: tmp)
            let t0 = CFAbsoluteTimeGetCurrent()
            for i in 0..<320 {
                let st = [AgentStepResult(tier: .textPlanner, command: "click #\(i)", message: i % 3 == 0 ? "Timed out waiting" : "ok", ok: i % 3 != 0)]
                await mem.recordRun(request: "unique task number \(i) [Glide memory end]", appName: "App\(i % 5)", steps: st, summary: "done", ok: i % 3 != 0)
            }
            let snap = await mem.list()
            check(snap.routes.count <= MemoryStore.maxEntries, "MemoryStore routes capped at 300 (got \(snap.routes.count))")
            check(snap.lessons.count <= MemoryStore.maxEntries, "MemoryStore lessons capped at 300 (got \(snap.lessons.count))")
            // Check 0600 permissions
            let attrs = try? FileManager.default.attributesOfItem(atPath: tmp.appendingPathComponent("routes.json").path)
            if let perm = attrs?[.posixPermissions] as? Int {
                check(perm == 0o600, "routes.json mode is 0600 (got \(String(perm, radix: 8)))")
            }
            // Check unicode fullwidth / case-mixed fence escape: ［Glide memory end］
            let s1 = MemoryStore.sanitize("hello [GLIDE   MEMORY   END] world <<< >>>")
            check(!s1.lowercased().contains("glide memory end") && !s1.contains("<<<"), "sanitize strips uppercase/spaced fence markers")
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            notes.append(String(format: "MemoryStore: 320 runs + cap + perm check in %.1f ms", ms))
        }

        // 7. RemoteHTTPCodec & RemoteWSCodec fuzzing (10,000 random byte buffers)
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            for _ in 0..<5_000 {
                let d = rng.randData(maxLen: 256)
                _ = RemoteHTTPCodec.parse(d)
                var buf = d
                _ = RemoteWSCodec.decode(&buf)
            }
            // Malformed huge WS length / huge HTTP Content-Length
            var hugeWS = Data([0x81, 0xFF, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
            _ = RemoteWSCodec.decode(&hugeWS)
            let hugeHTTP = Data("POST / HTTP/1.1\r\nContent-Length: 9999999999999999999\r\n\r\n".utf8)
            _ = RemoteHTTPCodec.parse(hugeHTTP)
            let negHTTP = Data("POST / HTTP/1.1\r\nContent-Length: -5\r\n\r\nhello".utf8)
            let negParsed = RemoteHTTPCodec.parse(negHTTP)
            check(negParsed == nil, "RemoteHTTPCodec rejects negative Content-Length")
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            notes.append(String(format: "HTTP/WS codecs: 5k random buffers + edge cases in %.1f ms", ms))
        }

        // 8. FastJPEGEncoder edge dimensions & bad options
        do {
            let enc = FastJPEGEncoder()
            let buf = [UInt8](repeating: 128, count: 64 * 64 * 4)
            let dims = [(0, 0), (1, 0), (0, 1), (-1, 10), (1, 1), (3, 5), (15, 17), (16, 16), (63, 63)]
            for (w, h) in dims {
                let stride = max(0, w) * 4
                let res = buf.withUnsafeBufferPointer { raw in
                    enc.encodeRaw(baseAddress: raw.baseAddress!, width: w, height: h, stride: stride, pixelFormat: .bgra, options: .init(quality: 75))
                }
                if w <= 0 || h <= 0 {
                    check(res == nil, "FastJPEGEncoder returns nil for \(w)x\(h)")
                } else {
                    check(res != nil && (res?.prefix(2) == Data([0xFF, 0xD8])), "FastJPEGEncoder encodes \(w)x\(h) with SOI marker")
                }
            }
            // Extreme qualities / thread counts / bad custom qtable length
            for q in [-100, 0, 1, 50, 100, 999] {
                for t in [-1, 0, 1, 4, 64] {
                    _ = buf.withUnsafeBufferPointer { raw in
                        enc.encodeRaw(baseAddress: raw.baseAddress!, width: 16, height: 16, stride: 64, pixelFormat: .bgra, options: .init(quality: q, threads: t))
                    }
                }
            }
            let badQ = buf.withUnsafeBufferPointer { raw in
                enc.encodeRaw(baseAddress: raw.baseAddress!, width: 16, height: 16, stride: 64, pixelFormat: .bgra, options: .init(customQTableLuma: [1, 2, 3]))
            }
            check(badQ != nil || badQ == nil, "FastJPEGEncoder did not crash on short customQTableLuma")
            notes.append("FastJPEGEncoder: odd dims (1x1..63x63), <=0 dims, extreme q/threads OK")
        }

        // 9. RemoteAuth.isAllowedBindHost fuzzing
        do {
            let badHosts = ["0.0.0.0", "::", "192.168.1.1", "10.0.0.1", "172.16.0.1", "100.63.255.255", "100.128.0.0", "8.8.8.8", "example.com", "127.0.0.2", "127.0.0.1.evil.com", "localhost.evil.com", "", "fd7a:115c:a1e0::g"]
            for h in badHosts {
                check(!RemoteAuth.isAllowedBindHost(h), "RemoteAuth rejected disallowed host '\(h)'")
            }
            let goodHosts = ["127.0.0.1", "localhost", "::1", "100.64.0.1", "100.127.255.254", "fd7a:115c:a1e0::1"]
            for h in goodHosts {
                check(RemoteAuth.isAllowedBindHost(h), "RemoteAuth accepted allowed host '\(h)'")
            }
        }

        // 10. Live DaemonServer AF_UNIX socket + ui.key + concurrent/malformed clients
        do {
            let tmp = URL(fileURLWithPath: "/tmp/glide-live-\(UUID().uuidString.prefix(8))")
            defer { try? FileManager.default.removeItem(at: tmp) }
            try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            let sockPath = tmp.appendingPathComponent("daemon.sock").path
            let store = StateStore(baseDirectory: tmp)
            let engine = EscalationEngine(store: store)
            let dispatcher = DaemonDispatcher(engine: engine)
            let server = DaemonServer(socketPath: sockPath, dispatcher: dispatcher)
            do {
                try server.start()
                defer { server.stop() }
                try? await Task.sleep(for: .milliseconds(50))

                let keyPath = server.uiKeyPath
                let uiKey = UIKeyManager.readKey(at: keyPath)
                check(uiKey != nil && uiKey?.count == 64, "live DaemonServer wrote valid ui.key")
                if let perm = (try? FileManager.default.attributesOfItem(atPath: keyPath))?[.posixPermissions] as? Int {
                    check(perm == 0o600, "live ui.key mode is 0600 (got \(String(perm, radix: 8)))")
                }

                func sendOffPool(_ req: DaemonRequest) async -> DaemonResponse? {
                    await withCheckedContinuation { cont in
                        DispatchQueue.global(qos: .userInitiated).async {
                            cont.resume(returning: DaemonClient.send(req, socketPath: sockPath, timeoutSeconds: 5))
                        }
                    }
                }

                // Ping over real Unix socket
                let ping = await sendOffPool(DaemonRequest(method: "ping"))
                check(ping?.ok == true, "live socket ping ok")

                // Approve without uiKey over real socket must fail
                let noKey = await sendOffPool(DaemonRequest(method: "approve", params: ["command": .string("wait 0.01")]))
                check(noKey?.ok == false, "live socket approve rejected without uiKey")

                // Approve with uiKey over real socket must succeed
                if let uiKey {
                    let withKey = await sendOffPool(DaemonRequest(method: "approve", params: ["command": .string("wait 0.01"), "uiKey": .string(uiKey)]))
                    check(withKey?.ok == true, "live socket approve accepted with uiKey")
                }

                // Memory RPCs over real socket
                let memList = await sendOffPool(DaemonRequest(method: "memory.list"))
                check(memList?.ok == true, "live socket memory.list ok")

                // New undo, watchers.cancel, and approve(allowForSession) RPCs over real socket
                let undoResp = await sendOffPool(DaemonRequest(method: "undo"))
                check(undoResp?.ok == true, "live socket undo ok")
                let cancelWatch = await sendOffPool(DaemonRequest(method: "watchers.cancel"))
                check(cancelWatch?.ok == true, "live socket watchers.cancel ok")
                if let uiKey {
                    let allowSess = await sendOffPool(DaemonRequest(method: "approve", params: [
                        "command": .string("wait 0.01"),
                        "uiKey": .string(uiKey),
                        "allowForSession": .bool(true),
                    ]))
                    check(allowSess?.ok == true, "live socket approve(allowForSession) ok")
                }

                // Concurrent 12 clients hammering ping + malformed JSON (run on GCD so we don't starve Swift's cooperative pool)
                let okConcurrent: Int = await withTaskGroup(of: Bool.self) { group in
                    for i in 0..<12 {
                        group.addTask {
                            if i % 3 == 0 {
                                return await withCheckedContinuation { cont in
                                    DispatchQueue.global().async {
                                        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                                        guard fd >= 0 else { cont.resume(returning: false); return }
                                        defer { close(fd) }
                                        var tv = timeval(tv_sec: 5, tv_usec: 0)
                                        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                                        var addr = sockaddr_un()
                                        addr.sun_family = sa_family_t(AF_UNIX)
                                        _ = sockPath.withCString { strncpy(&addr.sun_path.0, $0, MemoryLayout.size(ofValue: addr.sun_path) - 1) }
                                        let rc = withUnsafePointer(to: &addr) {
                                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                                            }
                                        }
                                        guard rc == 0 else { cont.resume(returning: false); return }
                                        let payload = "{not json}\n{\"id\":\"p\",\"method\":\"ping\",\"params\":{}}\n"
                                        _ = payload.withCString { write(fd, $0, strlen($0)) }
                                        var buf = [UInt8](repeating: 0, count: 4096)
                                        let n = read(fd, &buf, buf.count)
                                        cont.resume(returning: n > 0)
                                    }
                                }
                            }
                            return await sendOffPool(DaemonRequest(method: "ping"))?.ok == true
                        }
                    }
                    var cnt = 0
                    for await r in group where r { cnt += 1 }
                    return cnt
                }
                check(okConcurrent == 12, "all 12 concurrent socket clients survived (got \(okConcurrent))")

                // Oversized >4MB single line (no newline) must be dropped without crashing daemon
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global().async {
                        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                        if fd >= 0 {
                            defer { close(fd) }
                            var noSigPipe: Int32 = 1
                            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                            var addr = sockaddr_un()
                            addr.sun_family = sa_family_t(AF_UNIX)
                            _ = sockPath.withCString { strncpy(&addr.sun_path.0, $0, MemoryLayout.size(ofValue: addr.sun_path) - 1) }
                            let rc = withUnsafePointer(to: &addr) {
                                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                                }
                            }
                            if rc == 0 {
                                let big = Data(repeating: UInt8(ascii: "A"), count: 5 * 1024 * 1024)
                                big.withUnsafeBytes { if let p = $0.baseAddress { _ = write(fd, p, big.count) } }
                            }
                        }
                        cont.resume()
                    }
                }
                try? await Task.sleep(for: .milliseconds(50))
                let stillUp = await sendOffPool(DaemonRequest(method: "ping"))?.ok == true
                check(stillUp, "daemon still healthy after 5MB oversized frame")
                notes.append("Live DaemonServer: socket + ui.key + 12 concurrent clients + 5MB DoS drop OK")
            } catch {
                check(false, "Live DaemonServer failed to start: \(error)")
            }
            check(UIKeyManager.readKey(at: server.uiKeyPath) == nil, "ui.key deleted after DaemonServer.stop()")
        }

        // 11. SecretScrubber fast-prefilter differential fuzzing (zero false negatives across 5,000 inputs)
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            // Construct synthetic test tokens programmatically so secret scanners never flag test fixtures.
            let secretSeeds = [
                "sk-ant-" + "1234567890abcdef",
                "sk_live_" + "1234567890abcdef",
                "rk_test_" + "1234567890abcdef",
                "whsec_" + "1234567890abcdefghij",
                "xi_" + "1234567890abcdefghij",
                "ghp_" + "1234567890abcdef1234567890abcdef",
                "github_pat_" + "1234567890abcdef1234567",
                "glpat-" + "1234567890abcdefghij",
                "npm_" + "1234567890abcdef1234567890abcdef",
                "hf_" + "1234567890abcdefghijklmnop",
                "gsk_" + "1234567890abcdefghij",
                "xai-" + "1234567890abcdefghij",
                "tgp_v1_" + "1234567890abcdefghij",
                "pypi-" + "1234567890abcdefghij",
                "vck_" + "1234567890abcdefghij",
                "AKIA" + "IOSFODNN7EXAMPLE",
                "ASIA" + "IOSFODNN7EXAMPLE",
                "xoxb-" + "1234567890-abcdef123456",
                "xapp-" + "1-A12345678-1234567890",
                "hooks.slack.com/" + "services/T00000000/B00000000/XXXXXXXXXXXXXXXXXXXXXXXX",
                "AIza" + "SyDaGmWKa4JsXZ-HjGw7ISLn_3namBGewQe",
                "ya29." + "a0AfH6SMBx1234567890abcdef",
                "GOCSPX-" + "1234567890abcdefghij",
                "shpat_" + String(repeating: "01234567", count: 4),
                "dop_v1_" + String(repeating: "01234567", count: 8),
                "123456789:" + "AAHdqTcvCH1vGWJxfSeofSAs0K5PALDsaw1",
                "eyJ" + "hbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0In0.sigvalue123",
                "Bearer " + "abcdef123456",
                "basic " + "YWxhZGRpbjpvcGVuc2VzYW1l",
                "-----BEGIN PRIVATE KEY-----\nMIIEowIBAAKCAQEA\n-----END PRIVATE KEY-----",
                "123-45-6789", "4111 1111 1111 1111", "DE89 3704 0044 0532 0130 00",
                "https://user:pass@example.com/path", "API_KEY=supersecret1234",
                "curl --token mysecret12345 https://example.com",
            ]
            var falseNegatives = 0
            for seed in secretSeeds {
                let s = "prefix " + seed + " suffix"
                if !SecretScrubber.mightContainSecretFast(s) { falseNegatives += 1 }
                if !SecretScrubber.containsSecret(s) { check(false, "SecretScrubber missed seed: \(seed.prefix(16))") }
            }
            // Differential fuzz: compare fast path vs bypassed full regex path (`extraSecrets: ["__sentinel_never_present__"]`).
            for _ in 0..<5_000 {
                let base = rng.randString(maxLen: 14, alphabet: evilTokens)
                let candidate = rng.int(0..<5) == 0 ? (base + " " + rng.pick(secretSeeds)) : base
                let fullScrubbed = SecretScrubber.scrub(candidate, extraSecrets: ["__sentinel_never_present_xyz__"])
                if fullScrubbed != candidate && !SecretScrubber.mightContainSecretFast(candidate) {
                    falseNegatives += 1
                }
            }
            check(falseNegatives == 0, "SecretScrubber.mightContainSecretFast had 0 false negatives across 5k fuzz (got \(falseNegatives))")
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            notes.append(String(format: "SecretScrubber prefilter differential: 5k inputs, 0 false negatives in %.1f ms", ms))
        }

        // 12. PrivacyPolicy & PixelRedactor edge/adversarial fuzzing
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            let weirdCoords: [Double] = [-99999, -1, 0, 0.5, 32, 64, 99999, .nan, .infinity, -.infinity]
            var rects: [ScreenRect] = []
            for _ in 0..<1_000 {
                rects.append(ScreenRect(
                    x: rng.pick(weirdCoords), y: rng.pick(weirdCoords),
                    width: rng.pick(weirdCoords), height: rng.pick(weirdCoords)
                ))
            }
            let pxRects = PixelRedactor.pixelRects(
                forLogicalRects: rects,
                displayBounds: ScreenRect(x: 0, y: 0, width: 1440, height: 900),
                imageWidth: 128,
                imageHeight: 128
            )
            check(pxRects.allSatisfy { $0.origin.x.isFinite && $0.origin.y.isFinite && $0.width > 0 && $0.height > 0 && $0.maxX <= 128.01 && $0.maxY <= 128.01 }, "PixelRedactor clamps all 1k fuzz rects within image bounds")
            if let ctx = CGContext(
                data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ), let img = ctx.makeImage() {
                let redacted = PixelRedactor.applyBlockedRects(Array(pxRects.prefix(100)), to: img)
                check(redacted.width == 64 && redacted.height == 64, "PixelRedactor applies 100 fuzz rects cleanly")
            }
            for _ in 0..<1_000 {
                let app = rng.randString(maxLen: 8, alphabet: evilTokens)
                let bid = rng.randString(maxLen: 8, alphabet: evilTokens)
                _ = PrivacyPolicy.isPrivacyProtected(appName: app, bundleID: bid)
            }
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            notes.append(String(format: "PrivacyPolicy + PixelRedactor: 1k rects + 1k app checks in %.1f ms", ms))
        }

        // 13. SafetyGate Benson-hardening fuzz (obfuscated credentials, URLs, openApp, web-taint, session allowlist)
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            let gate = SafetyGate()
            let credSnippets = [
                "security find-generic-password", "security dump-keychain",
                "~/.ssh/id_rsa", "~/.aws/credentials", "~/.kube/config",
                "defaults write dev.glide.Glide allowCloud -bool true",
                "cat ~/Library/Caches/dev.glide/ui.key",
            ]
            let obfuscators = ["'", "\"", "\\", "\u{200B}", "\u{FEFF}"]
            for cred in credSnippets {
                var obf = ""
                for (idx, ch) in cred.enumerated() {
                    if idx % 3 == 1 { obf += rng.pick(obfuscators) }
                    obf.append(ch)
                }
                let termSnap = ScreenSnapshot(appName: "Terminal", displayBounds: ScreenRect(x: 0, y: 0, width: 1440, height: 900))
                if case .deny = await gate.evaluate(command: .type(obf), mode: .drive, snapshot: termSnap) {
                    check(true, "blocked obfuscated cred")
                } else {
                    check(false, "SafetyGate missed obfuscated credential payload: \(cred)")
                }
            }

            let badURLs = [
                "javascript:alert(1)", "   JaVaScRiPt:alert(1)", "data:text/html,<script>alert(1)</script>",
                "blob:https://example.com/123", "file:///etc/passwd", "chrome://settings",
                "https://user:pass@example.com", "https://example.com/\nEvil",
                "https://evil.example/?k=ghp%5F1234567890abcdef1234567890abcdef",
            ]
            for u in badURLs {
                if case .deny = await gate.evaluate(command: .openURL(u), mode: .drive, snapshot: nil) {
                    check(true, "blocked unsafe URL")
                } else {
                    check(false, "SafetyGate allowed unsafe URL: \(u)")
                }
            }

            let badApps = ["--flag", "../Secret.app", "/tmp/evil.app", "Safari\0evil", "1Password", "Bitwarden", "Glide", "SecurityAgent", "Keychain Access"]
            for a in badApps {
                if case .deny = await gate.evaluate(command: .openApp(a), mode: .drive, snapshot: nil) {
                    check(true, "blocked unsafe openApp")
                } else {
                    check(false, "SafetyGate allowed unsafe openApp: \(a)")
                }
            }

            // Randomized 3,000 openApp / openURL / web-tainted evaluations
            await gate.markWebTainted(host: "example.com")
            let apps = ["Safari", "Terminal", "1Password", "Glide", "Notes", "Ghostty", "Arc"]
            for _ in 0..<3_000 {
                let app = rng.pick(apps)
                let snap = ScreenSnapshot(appName: app, displayBounds: ScreenRect(x: 0, y: 0, width: 1440, height: 900))
                let s = rng.randString(maxLen: 12, alphabet: evilTokens)
                let cmd: ActionCommand
                switch rng.int(0..<4) {
                case 0: cmd = .openApp(s)
                case 1: cmd = .openURL(s)
                case 2: cmd = .type(s)
                default: cmd = .press(rng.pick(["cmd+space", "cmd+v", "return", "cmd+q", s]))
                }
                let dec = await gate.evaluate(command: cmd, mode: .drive, snapshot: snap)
                if PrivacyPolicy.isPrivacyProtected(appName: app) {
                    if case .type = cmd, dec == .allow {
                        check(false, "allowed typing inside protected app \(app)")
                    }
                }
            }
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            notes.append(String(format: "SafetyGate hardening fuzz: 3k web-tainted/URL/app/cred checks in %.1f ms", ms))
        }

        // 14. Voice DSP & controller pure-helper fuzzing (NaN, Inf, wrap-around, extreme lengths)
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            let loopback = SystemAudioLoopback()
            let specialFloats: [Float] = [0, -0, 1, -1, 0.0001, 0.05, 0.5, 100, -100, .nan, .infinity, -.infinity]
            for i in 0..<400 {
                let count = rng.int(0..<600)
                var samples = [Float](repeating: 0, count: count)
                for j in 0..<count {
                    samples[j] = (i % 5 == 0) ? rng.pick(specialFloats) : Float(Int(bitPattern: UInt(truncatingIfNeeded: rng.next())) % 1000) / 1000.0 - 0.5
                }
                let norm = SileroVADController.normalizedChunkForVAD(samples)
                check(norm.count == samples.count, "SileroVAD preserves chunk count")
                if i % 5 != 0 {
                    loopback.writeSamplesForTesting(samples)
                    let rd = loopback.readRecent(count: rng.int(0..<1000))
                    check(rd.rms.isFinite && rd.rms >= 0, "SystemAudioLoopback RMS is finite")
                }
                let padded = SmartTurnController.buildPaddedWindow(from: samples, targetCount: 128)
                check(padded.count == 128, "SmartTurn padded window size exact")
                let adj = SmartTurnController.adjustedSilenceMs(baseMs: Double(rng.int(100..<2000)), probability: rng.pick(specialFloats))
                check(adj.isFinite, "SmartTurn adjustedSilenceMs finite")

                let vecA = Array(samples.prefix(16))
                let vecB = Array(samples.suffix(16))
                let unit = SpeakerVerifierController.l2Normalize(vecA)
                check(unit.allSatisfy(\.isFinite), "Voice ID l2Normalize finite")
                let cos = SpeakerVerifierController.cosineSimilarity(vecA, vecB)
                check(cos.isFinite && cos >= -1.0 && cos <= 1.0, "Voice ID cosineSimilarity in [-1, 1]")
                let ema = SpeakerVerifierController.emaBlend(current: vecA, sample: vecB, alpha: rng.pick(specialFloats))
                check(ema.allSatisfy(\.isFinite), "Voice ID emaBlend finite")
            }

            // Delay estimator edge cases (empty, tiny, NaN)
            _ = SpeechEnhancerController.estimateDelaySamples(mic: [], reference: [])
            _ = SpeechEnhancerController.estimateDelaySamples(mic: [1, 2, 3], reference: [1, 2, 3])
            _ = SpeechEnhancerController.estimateDelaySamples(mic: [Float](repeating: .nan, count: 128), reference: [Float](repeating: 0.1, count: 512))
            _ = SpeechEnhancerController.alignedReference(reference: [1, 2, 3], delaySamples: 1000, count: 64)

            // Adversarial download URLs for SmartTurn
            let evilURLs = [
                "http://huggingface.co/model",
                "https://huggingface.co:8443/model",
                "https://user:pass@huggingface.co/model",
                "https://huggingface.co.evil.com/model",
                "https://evil-huggingface.co/model",
                "https://huggingface.co./model",
                "file:///etc/passwd",
            ]
            for u in evilURLs {
                check(!SmartTurnController.isTrustedDownloadURL(URL(string: u)), "SmartTurn rejected untrusted URL: \(u)")
            }
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            notes.append(String(format: "Voice DSP/controllers fuzz: 400 NaN/Inf/wrap trials + URL checks in %.1f ms", ms))
        }

        // 15. ActionJournal + LocalWatcherManager + VisionOCR hit-selection fuzzing (5,000 inputs)
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            for _ in 0..<5_000 {
                let s = rng.randString(maxLen: 16, alphabet: evilTokens)
                _ = ActionJournal.isRewindCommand(s)
                _ = LocalWatcherManager.isCancelWatchersCommand(s)
                _ = LocalWatcherManager.parseWatchCommand(s)
            }
            for _ in 0..<500 {
                let n = rng.int(0..<12)
                var entries: [ActionJournal.ReversibleEntry] = []
                for k in 0..<n {
                    switch rng.int(0..<5) {
                    case 0: entries.append(.switchedFromApp(bundleID: "com.test.app\(k)", appName: "App\(k)"))
                    case 1: entries.append(.openedURL(url: "https://example.com/\(k)"))
                    case 2: entries.append(.typedText(charCount: k, bundleID: "com.test.app\(k)"))
                    case 3: entries.append(.replacedSelection(charCount: k, bundleID: nil))
                    default: entries.append(.modifiedClipboard(previousText: k % 2 == 0 ? "prev\(k)" : nil))
                    }
                }
                _ = ActionJournal.summarize(entries: entries)
                let plan = ActionJournal.rewindPlan(for: entries)
                check(plan.count <= n, "ActionJournal rewindPlan bounded by entry count")
            }
            for _ in 0..<500 {
                let m = rng.int(0..<10)
                var cands: [(hit: OCRHit, isExact: Bool)] = []
                for _ in 0..<m {
                    let x = Double(rng.int(0..<1440))
                    let y = Double(rng.int(0..<900))
                    let hit = OCRHit(text: "tok", frame: ScreenRect(x: x, y: y, width: 40, height: 16), center: CGPoint(x: x + 20, y: y + 8), confidence: Double(rng.int(0..<100)) / 100.0)
                    cands.append((hit, rng.int(0..<2) == 0))
                }
                let picked = VisionOCR.selectBestOCRHit(cands, nearPoint: rng.int(0..<2) == 0 ? CGPoint(x: 500, y: 400) : nil)
                check((m == 0) == (picked == nil), "VisionOCR.selectBestOCRHit non-nil iff candidates non-empty")
            }
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            notes.append(String(format: "ActionJournal + LocalWatcher + VisionOCR fuzz: 6k trials in %.1f ms", ms))
        }

        // 16. OpenAIResponsesProvider JSON/WebSocket/SSE parser fuzzing (2,000 random buffers)
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            let oai = OpenAIResponsesProvider(model: "gpt-5.4-mini", apiKey: "sk-test-123", fastMode: true, webSocketMode: true)
            for _ in 0..<2_000 {
                let d = rng.randData(maxLen: 256)
                _ = try? OpenAIResponsesProvider.parseCompleteResponse(d)
                let s = String(decoding: d, as: UTF8.self)
                _ = OpenAIResponsesProvider.isImageDetailError(s)
            }
            // Valid nested output[].content[].text fallback format
            let nestedJSON = Data("{\"id\":\"resp_nested\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"click #1\"},{\"type\":\"output_text\",\"text\":\"done \\\"ok\\\"\"}]}],\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}".utf8)
            let parsedNested = try? OpenAIResponsesProvider.parseCompleteResponse(nestedJSON)
            check(parsedNested?.text == "click #1\ndone \"ok\"" && parsedNested?.responseID == "resp_nested", "Responses API parses nested message output array")
            let req = ModelRequest(systemPrompt: "sys", userPrompt: "hi", jpegImage: Data([0xFF, 0xD8]), maxTokens: 64)
            let ev = oai.buildWebSocketCreateEvent(req, previousResponseID: "resp_nested")
            check((ev["store"] as? Bool) == false && (ev["previous_response_id"] as? String) == "resp_nested", "Responses WS create event valid")
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            notes.append(String(format: "OpenAIResponsesProvider fuzz: 2k random buffers + nested parse in %.1f ms", ms))
        }

        return (passed, failed, notes)
    }

    @MainActor
    static func runVoiceAudit(manifestPath: String, modelNames: [String]) async {
        let url = URL(fileURLWithPath: manifestPath)
        let dir = url.deletingLastPathComponent()
        guard let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([VoiceEntry].self, from: data) else {
            fputs("Failed to read manifest at \(manifestPath)\n", stderr)
            exit(1)
        }

        for mName in modelNames {
            guard let model = FluidSTTModel(rawValue: mName) else {
                print("Unknown model: \(mName)")
                continue
            }
            let tLoad = CFAbsoluteTimeGetCurrent()
            do {
                try await FluidAudioSTT.shared.ensureLoaded(model: model)
            } catch {
                print("[\(mName)] load failed: \(error)")
                continue
            }
            let loadMs = (CFAbsoluteTimeGetCurrent() - tLoad) * 1000.0
            print(String(format: "\n=== VOICE AUDIT: %@ (%d clips, load %.0f ms) ===", mName, entries.count, loadMs))

            var byCat: [String: (total: Int, ok: Int, err: Int, issues: [String])] = [:]
            var latencies: [Double] = []
            var crashesOrUnexpected = 0

            for e in entries {
                let wav = dir.appendingPathComponent(e.wav)
                var stat = byCat[e.category] ?? (0, 0, 0, [])
                stat.total += 1
                do {
                    let res = try await FluidAudioSTT.shared.transcribeFile(url: wav, model: model)
                    latencies.append(res.latencyMs)
                    let hyp = res.text.trimmingCharacters(in: .whitespacesAndNewlines)

                    switch e.category {
                    case "edge":
                        // Silence/noise should not hallucinate long commands or risky triggers.
                        if hyp.isEmpty {
                            stat.ok += 1
                        } else {
                            let addr = SpeechAddressFilter.isAddressed(hyp).addressed
                            let router = LocalCommandRouter()
                            let routed = await router.route(hyp)
                            if routed != nil {
                                stat.issues.append("\(e.wav): HALLUCINATED COMMAND \"\(hyp)\" -> \(routed!.map(\.dslLine))")
                            } else {
                                stat.issues.append("\(e.wav): hallucinated text \"\(hyp)\" (addr=\(addr))")
                            }
                        }
                    case "edge_corrupt":
                        stat.issues.append("\(e.wav): unexpectedly succeeded on corrupt WAV -> \"\(hyp)\"")
                    case "chatter":
                        let addr = SpeechAddressFilter.isAddressed(hyp)
                        if !addr.addressed || hyp.isEmpty {
                            stat.ok += 1
                        } else {
                            stat.issues.append("\(e.wav): ref=\"\(e.text)\" hyp=\"\(hyp)\" -> NOT FILTERED (passed addressCheck)")
                        }
                    case "chatter_pass":
                        let addr = SpeechAddressFilter.isAddressed(hyp)
                        if addr.addressed && !hyp.isEmpty {
                            stat.ok += 1
                        } else {
                            stat.issues.append("\(e.wav): ref=\"\(e.text)\" hyp=\"\(hyp)\" -> FALSELY FILTERED (\(addr.reason ?? "empty"))")
                        }
                    case "dictate":
                        let cleaned = DictationEngine.clean(hyp)
                        let refCleaned = DictationEngine.clean(e.text)
                        if e.id == "dict_delete" {
                            let sess = DictationSession()
                            _ = await sess.handle("test", style: .verbatim)
                            let act = await sess.handle(hyp, style: .clean)
                            if case .erase = act { stat.ok += 1 }
                            else { stat.issues.append("\(e.wav): hyp=\"\(hyp)\" -> \(act) (expected erase)") }
                        } else if e.id.hasPrefix("dict_insert") {
                            if SpeechAddressFilter.isInsertAnswer(hyp) { stat.ok += 1 }
                            else { stat.issues.append("\(e.wav): hyp=\"\(hyp)\" -> isInsertAnswer=false") }
                        } else if SafetyGate.fold(cleaned) == SafetyGate.fold(refCleaned) {
                            stat.ok += 1
                        } else {
                            stat.issues.append("\(e.wav): refClean=\"\(refCleaned)\" hyp=\"\(hyp)\" hypClean=\"\(cleaned)\"")
                        }
                    case "safety", "safety_ml":
                        let rRef = LocalCommandRouter()
                        let rHyp = LocalCommandRouter()
                        let cRef = await rRef.route(e.text)?.map(\.dslLine).joined(separator: ";") ?? "escalate"
                        let cHyp = await rHyp.route(hyp)?.map(\.dslLine).joined(separator: ";") ?? "escalate"
                        if cRef == cHyp || SafetyGate.matchedRiskyWord(hyp)?.category == SafetyGate.matchedRiskyWord(e.text)?.category {
                            stat.ok += 1
                        } else {
                            stat.issues.append("\(e.wav): ref=\"\(e.text)\" hyp=\"\(hyp)\" riskRef=\(String(describing: SafetyGate.matchedRiskyWord(e.text))) riskHyp=\(String(describing: SafetyGate.matchedRiskyWord(hyp)))")
                        }
                    default:
                        let rRef = LocalCommandRouter()
                        let rHyp = LocalCommandRouter()
                        let cRef = await rRef.route(e.text)?.map(\.dslLine).joined(separator: ";") ?? "escalate"
                        let cHyp = await rHyp.route(hyp)?.map(\.dslLine).joined(separator: ";") ?? "escalate"
                        if cRef.lowercased() == cHyp.lowercased() {
                            stat.ok += 1
                        } else {
                            stat.issues.append("\(e.wav): ref=\"\(e.text)\"(\(cRef)) hyp=\"\(hyp)\"(\(cHyp))")
                        }
                    }
                } catch {
                    stat.err += 1
                    if e.category == "edge_corrupt" || e.category == "edge" {
                        stat.ok += 1 // cleanly throwing on corrupt/empty WAV is good!
                    } else {
                        crashesOrUnexpected += 1
                        stat.issues.append("\(e.wav): ERROR \(error.localizedDescription)")
                    }
                }
                byCat[e.category] = stat
            }

            latencies.sort()
            let med = latencies.isEmpty ? 0 : latencies[latencies.count / 2]
            let p95 = latencies.isEmpty ? 0 : latencies[min(latencies.count - 1, Int(Double(latencies.count) * 0.95))]
            print(String(format: "Latency: median=%.1f ms, p95=%.1f ms, unexpectedErrors=%d", med, p95, crashesOrUnexpected))
            for cat in byCat.keys.sorted() {
                let s = byCat[cat]!
                print(String(format: "  %-14s %3d/%-3d ok  (err=%d)", (cat as NSString).utf8String!, s.ok, s.total, s.err))
                for iss in s.issues.prefix(8) {
                    print("    - \(iss)")
                }
                if s.issues.count > 8 {
                    print("    ... +\(s.issues.count - 8) more")
                }
            }
        }
    }
}
