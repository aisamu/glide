import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import GlideCore
import ImageIO

@main
@MainActor
struct GlideSelfTest {
    static var passed = 0
    static var failed = 0

    static func expect(_ cond: Bool, _ msg: String, file: String = #fileID, line: Int = #line) {
        if cond {
            passed += 1
        } else {
            failed += 1
            fputs("FAIL [\(file):\(line)]: \(msg)\n", stderr)
        }
    }

    static func main() async {
        testActionCommandDSL()
        await testLocalCommandRouter()
        await testSafetyGate()
        testSnapshotDeltaAndScrubber()
        testFrameDiffer()
        testWindowMath()
        await testPracticeEscalation()
        await testRemoteAuthAndBindHost()
        testWebSocketAndHTTPCoding()
        testTileDiffEncoder()
        testFastJPEGEncoder()
        await testStateStoreCache()
        testVideoToolboxEncoder()
        testConfigBackwardCompat()
        testRemoteServerRejectsWildcard()

        print("GlideSelfTest: \(passed) passed, \(failed) failed")
        if failed > 0 { exit(1) }
    }

    static func testActionCommandDSL() {
        expect(ActionCommand.parse(line: "click #4") == .clickIndex(4), "parse click #4")
        expect(ActionCommand.parse(line: "doubleclick 12") == .clickIndex(12, clicks: 2), "parse doubleclick 12")
        expect(ActionCommand.parse(line: "click 100 200") == .clickPoint(x: 100, y: 200), "parse click coords")
        expect(ActionCommand.parse(line: "type \"hello world\"") == .type("hello world"), "parse quoted type")
        expect(ActionCommand.parse(line: "press cmd+shift+t") == .press("cmd+shift+t"), "parse chord")
        expect(ActionCommand.parse(line: "scroll down 8") == .scroll(direction: .down, amount: 8), "parse scroll")
        expect(ActionCommand.parse(line: "menu \"File > Export > PDF\"") == .menu(["File", "Export", "PDF"]), "parse menu")
        expect(ActionCommand.parse(line: "tile Safari left-half") == nil, "reject unknown layout")
        expect(ActionCommand.parse(line: "tile Safari left") == .tile(app: "Safari", layout: .left), "parse tile app")
        expect(ActionCommand.parse(line: "open raycast://confetti") == .raycast("raycast://confetti"), "parse raycast url")
        expect(ActionCommand.parse(line: "1. done \"All set\"") == .done("All set"), "strip numbered bullet")
        expect(ActionCommand.parse(line: "```") == nil, "ignore code fence")
    }

    static func testLocalCommandRouter() async {
        let router = LocalCommandRouter()
        let workflows = [SavedWorkflow(name: "Find", trigger: "find", steps: ["press cmd+f", "type \"{{arg}}\""])]

        expect(await router.route("scroll down") == [.scroll(direction: .down, amount: 6)], "en scroll")
        expect(await router.route("desplázate hacia abajo") == [.scroll(direction: .down, amount: 6)], "es scroll")
        expect(await router.route("向下滚动") == [.scroll(direction: .down, amount: 6)], "zh scroll")
        expect(await router.route("a little more") == [.scroll(direction: .down, amount: 3)], "relative repeat")
        expect(await router.route("next tab") == [.press("ctrl+tab")], "next tab")
        expect(await router.route("show numbers") == [.showNumbers], "show numbers")
        expect(await router.route("confetti") == [.raycast("raycast://confetti")], "raycast confetti")
        expect(await router.route("put Safari on the left half") == [.tile(app: "Safari", layout: .left)], "natural tile")
        expect(await router.route("find glide", workflows: workflows) == [.press("cmd+f"), .type("glide")], "workflow arg")

        let polite = await router.route("Could you please click the Star button?")
        expect(polite == [.clickLabel("Star")], "polite click route: \(String(describing: polite))")
        expect(await router.cleanTargetNoun("the Star button") == "Star", "clean target noun")
    }

    static func testSafetyGate() async {
        let gate = SafetyGate()
        let secureSnap = ScreenSnapshot(
            appName: "Safari",
            displayBounds: ScreenRect(x: 0, y: 0, width: 1440, height: 900),
            elements: [
                ScreenElement(index: 1, role: "AXButton", label: "Send Email", frame: ScreenRect(x: 100, y: 100, width: 80, height: 30), source: .accessibility),
                ScreenElement(index: 2, role: "AXSecureTextField", label: "Password", frame: ScreenRect(x: 100, y: 150, width: 200, height: 30), source: .accessibility, isSecure: true),
            ],
            focusedIsSecure: true
        )

        if case .deny = await gate.evaluate(command: .type("secret123"), mode: .drive, snapshot: secureSnap) {
            expect(true, "block password typing")
        } else {
            expect(false, "should block password typing")
        }

        if case .confirm(_, let risk) = await gate.evaluate(command: .clickIndex(1), mode: .drive, snapshot: secureSnap) {
            expect(risk == .high, "send button requires high-risk confirm")
        } else {
            expect(false, "send button should require confirm")
        }

        let normalSnap = ScreenSnapshot(appName: "Terminal", displayBounds: ScreenRect(x: 0, y: 0, width: 1440, height: 900))
        if case .confirm(_, let risk) = await gate.evaluate(command: .type("rm -rf /tmp/foo"), mode: .drive, snapshot: normalSnap) {
            expect(risk == .critical, "destructive shell requires critical confirm")
        } else {
            expect(false, "rm -rf should confirm")
        }

        await gate.updateOverlayFrames([ScreenRect(x: 1000, y: 20, width: 300, height: 60)])
        if case .deny = await gate.evaluate(command: .clickPoint(x: 1100, y: 40), mode: .drive, snapshot: normalSnap) {
            expect(true, "reject self-click")
        } else {
            expect(false, "should reject self-click")
        }

        // Stall detection triggers on 3rd identical batch.
        expect(await gate.checkBatchStall(commands: [.clickIndex(1)], frameHash: 42) == false, "batch 1 ok")
        expect(await gate.checkBatchStall(commands: [.clickIndex(1)], frameHash: 42) == false, "batch 2 ok")
        expect(await gate.checkBatchStall(commands: [.clickIndex(1)], frameHash: 42) == true, "batch 3 stalls")
    }

    static func testSnapshotDeltaAndScrubber() {
        let e1 = ScreenElement(index: 1, role: "AXButton", label: "Save", frame: ScreenRect(x: 10, y: 10, width: 60, height: 24), source: .accessibility)
        let e2 = ScreenElement(index: 2, role: "AXButton", label: "Cancel", frame: ScreenRect(x: 80, y: 10, width: 60, height: 24), source: .accessibility)
        let s1 = ScreenSnapshot(appName: "Notes", pid: 1, windowTitle: "Doc", displayBounds: ScreenRect(x: 0, y: 0, width: 1000, height: 800), elements: [e1, e2])
        let s2 = ScreenSnapshot(appName: "Notes", pid: 1, windowTitle: "Doc", displayBounds: ScreenRect(x: 0, y: 0, width: 1000, height: 800), elements: [e1, e2])
        expect(s2.deltaDigest(from: s1).contains("unchanged"), "identical snapshot produces unchanged delta")

        let e3 = ScreenElement(index: 3, role: "AXStaticText", label: "Saved!", frame: ScreenRect(x: 150, y: 10, width: 60, height: 24), source: .accessibility)
        let s3 = ScreenSnapshot(appName: "Notes", pid: 1, windowTitle: "Doc", displayBounds: ScreenRect(x: 0, y: 0, width: 1000, height: 800), elements: [e1, e2, e3])
        expect(s3.deltaDigest(from: s1).hasPrefix("DELTA APP: Notes"), "small delta emits DELTA prefix")

        let scrubbed = SecretScrubber.scrub("Using sk-ant-1234567890abcdef1234 and Bearer abcdefghijklmnop and ?key=AIzaSyA12345678901234567890")
        expect(!scrubbed.contains("1234567890"), "scrubbed anthropic key")
        expect(!scrubbed.contains("abcdefghijklmnop"), "scrubbed bearer token")
        expect(!scrubbed.contains("AIzaSy"), "scrubbed gemini key")
    }

    static func testFrameDiffer() {
        func makeSolidImage(gray: UInt8) -> CGImage {
            let w = 144, h = 96
            var buf = [UInt8](repeating: gray, count: w * h)
            // Add a deterministic left-to-right gradient in the top-left corner so dHash is non-zero.
            for y in 0..<24 {
                for x in 0..<36 {
                    buf[y * w + x] = UInt8((Int(gray) + x * 4) % 256)
                }
            }
            let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
            return ctx.makeImage()!
        }

        let imgA = makeSolidImage(gray: 80)
        let d1 = FrameDiffer.analyze(image: imgA, previousHash: nil, previousTiles: nil)
        let d2 = FrameDiffer.analyze(image: imgA, previousHash: d1.dHash, previousTiles: d1.tileHashes)
        expect(d2.unchanged, "same image is unchanged")
    }

    static func testWindowMath() {
        let vis = ScreenRect(x: 0, y: 25, width: 1440, height: 875)
        let cur = ScreenRect(x: 100, y: 100, width: 800, height: 600)
        let left = WindowManager.computeFrame(visible: vis, layout: .left, current: cur)
        expect(left.width == 720 && left.x == 0 && left.height == 875, "left half math")
        let br = WindowManager.computeFrame(visible: vis, layout: .bottomRight, current: cur)
        expect(br.x == 720 && br.y == 462.5 && br.width == 720 && br.height == 437.5, "bottom right math")
    }

    static func testPracticeEscalation() async {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("glide-test-\(UUID().uuidString)")
        let store = StateStore(baseDirectory: tmp)
        let engine = EscalationEngine(store: store)

        let r1 = await engine.run(request: "Click Star", modeOverride: .drive, practiceMode: true, autoApprove: true)
        expect(r1.totalInputTokens == 0 && !r1.sentImage, "Practice click uses 0 tokens & 0 images")
        let st1 = await engine.practice.currentState()
        expect(st1.starred, "Practice note is now starred")

        let r2 = await engine.run(request: "Please mark this note as a favorite", modeOverride: .drive, providerOverride: "fake:demo", practiceMode: true, autoApprove: true)
        expect(r2.tier == .textPlanner, "Unmatched intent escalates to Tier 4 text planner")

        // Verb-less unique button match ("Star" without saying "click") stays at T1 with 0 tokens.
        _ = await engine.practice.reset()
        let r3 = await engine.run(request: "Star", modeOverride: .drive, practiceMode: true, autoApprove: true)
        expect(r3.tier == .accessibility && r3.totalInputTokens == 0, "Verb-less 'Star' resolves at T1 with 0 tokens")
        let st3 = await engine.practice.currentState()
        expect(st3.starred, "Verb-less 'Star' toggled Practice note")

        // Unique match check returns isUnique == true when only one button matches.
        let snap = await engine.practice.snapshot()
        let (m, unique) = AccessibilityReader.match(query: "Star", in: snap.elements)
        expect(m?.label == "Star" && unique, "Single AX match is reported unique")
        try? FileManager.default.removeItem(at: tmp)
    }

    static func testRemoteAuthAndBindHost() async {
        for ok in ["127.0.0.1", "localhost", "::1", "100.64.0.1", "100.100.42.7", "100.127.255.254", "fd7a:115c:a1e0::1"] {
            expect(RemoteAuth.isAllowedBindHost(ok), "allow bind host \(ok)")
        }
        for bad in ["0.0.0.0", "::", "192.168.1.10", "10.0.0.1", "100.63.255.255", "100.128.0.1", "8.8.8.8", ""] {
            expect(!RemoteAuth.isAllowedBindHost(bad), "reject bind host \(bad)")
        }
        let tok = RemoteAuth.generatePairingToken()
        expect(tok.count == 14 && tok.split(separator: "-").count == 3, "pairing token XXXX-XXXX-XXXX format")
        expect(RemoteAuth.constantTimeEquals("ABCD-1234", "ABCD-1234"), "constantTimeEquals match")
        expect(!RemoteAuth.constantTimeEquals("ABCD-1234", "ABCD-1235"), "constantTimeEquals mismatch")
        expect(!RemoteAuth.constantTimeEquals("", ""), "constantTimeEquals rejects empty")

        let store = RemoteSessionStore(sessionTTL: 60, maxFailures: 3, lockoutSeconds: 30)
        let alice = RemoteIdentity(tailscaleLogin: "alice@example.com", tailscaleName: "Alice", peerDescription: "100.64.0.2")
        let deniedUser = await store.authenticate(presentedToken: tok, expectedToken: tok, identity: alice, allowlist: ["bob@example.com"], peerKey: "p1")
        if case .unauthorized = deniedUser { expect(true, "allowlist blocks unlisted Tailscale user") }
        else { expect(false, "allowlist should block unlisted user") }

        let okAuth = await store.authenticate(presentedToken: tok.lowercased(), expectedToken: tok, identity: alice, allowlist: ["alice@example.com"], peerKey: "p1")
        if case .authorized = okAuth { expect(true, "case-insensitive pairing token accepted") }
        else { expect(false, "pairing token should succeed") }

        let sid = await store.issueSession(for: alice)
        let valid = await store.validateSession(cookieHeader: "foo=1; glide_sid=\(sid)", identity: alice, allowlist: ["alice@example.com"])
        expect(valid?.tailscaleLogin == "alice@example.com", "session cookie validates")
        await store.revokeAll()
        let revoked = await store.validateSession(cookieHeader: "glide_sid=\(sid)", identity: alice, allowlist: [])
        expect(revoked == nil, "revokeAll invalidates session")

        for _ in 0..<3 {
            _ = await store.authenticate(presentedToken: "BAD", expectedToken: tok, identity: alice, allowlist: [], peerKey: "brute")
        }
        let locked = await store.authenticate(presentedToken: tok, expectedToken: tok, identity: alice, allowlist: [], peerKey: "brute")
        if case .rateLimited = locked { expect(true, "rate limits after repeated failures") }
        else { expect(false, "should rate limit after 3 failures") }
    }

    static func testWebSocketAndHTTPCoding() {
        // RFC 6455 section 1.3 canonical test vector.
        let accept = RemoteHTTPCodec.websocketAcceptKey(for: "dGhlIHNhbXBsZSBub25jZQ==")
        expect(accept == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", "RFC 6455 Sec-WebSocket-Accept vector")

        let raw = "POST /api/pair?foo=bar%20baz HTTP/1.1\r\nHost: 127.0.0.1:7842\r\nContent-Length: 15\r\nTailscale-User-Login: u@ts\r\n\r\n{\"token\":\"123\"}"
        expect(RemoteHTTPCodec.parse(Data(raw.prefix(20).utf8)) == nil, "partial HTTP returns nil")
        let parsed = RemoteHTTPCodec.parse(Data(raw.utf8))
        expect(parsed?.request.path == "/api/pair" && parsed?.request.queryItem("foo") == "bar baz", "HTTP path & query decoded")
        expect(parsed?.request.header("tailscale-user-login") == "u@ts", "HTTP header case-insensitive")

        let big = Data(repeating: 0x5A, count: 300)
        var wire = RemoteWSCodec.encode(opcode: .binary, payload: big)
        if case .frame(let f) = RemoteWSCodec.decode(&wire) {
            expect(f.opcode == .binary && f.payload == big && wire.isEmpty, "WS 16-bit binary frame round-trip")
        } else {
            expect(false, "WS decode failed")
        }

        // Masked client text frame ("Hi")
        let mask: [UInt8] = [0x37, 0xFA, 0x21, 0x3D]
        var masked = Data([0x81, 0x82])
        masked.append(contentsOf: mask)
        masked.append(UInt8(ascii: "H") ^ mask[0])
        masked.append(UInt8(ascii: "i") ^ mask[1])
        if case .frame(let f) = RemoteWSCodec.decode(&masked) {
            expect(f.opcode == .text && String(data: f.payload, encoding: .utf8) == "Hi", "WS masked client frame unmasked")
        } else {
            expect(false, "WS masked decode failed")
        }
    }

    static func testTileDiffEncoder() {
        func makeFrame(patchTopLeft: Bool) -> CGImage {
            let w = 320, h = 240
            let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )!
            ctx.setFillColor(red: 0.12, green: 0.12, blue: 0.12, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            if patchTopLeft {
                // Draw high-contrast stripes in top-left corner (CGContext Y=0 is bottom, so top is y = h - 36).
                for i in 0..<8 {
                    ctx.setFillColor(red: i % 2 == 0 ? 0.95 : 0.05, green: 0.2, blue: 0.2, alpha: 1)
                    ctx.fill(CGRect(x: i * 4, y: h - 36, width: 4, height: 32))
                }
            }
            return ctx.makeImage()!
        }

        let enc = TileDiffEncoder()
        let img1 = makeFrame(patchTopLeft: false)
        let first = enc.encode(image: img1, maxWidth: 320)
        expect(first?.first == RemoteBinaryType.fullJPEG.rawValue, "first frame is 0x01 full JPEG")
        let idle = enc.encode(image: img1, maxWidth: 320)
        expect(idle == nil, "unchanged frame emits nil (0 B/s idle)")

        let img2 = makeFrame(patchTopLeft: true)
        let patch = enc.encode(image: img2, maxWidth: 320)
        expect(patch?.first == RemoteBinaryType.tilePatch.rawValue, "single-tile edit emits 0x02 tile patch")
        if let p = patch, p.count >= 8 {
            let tx = (UInt16(p[4]) << 8) | UInt16(p[5])
            let ty = (UInt16(p[6]) << 8) | UInt16(p[7])
            expect(tx == 0 && ty == 0, "top-left edit maps to tile (0,0), got (\(tx),\(ty))")
        }
        enc.requestKeyframe()
        let kf = enc.encode(image: img2, maxWidth: 320)
        expect(kf?.first == RemoteBinaryType.fullJPEG.rawValue, "requestKeyframe forces 0x01 full JPEG")
    }

    static func testFastJPEGEncoder() {
        expect(!FastJPEGEncoder.activeISA.isEmpty, "FastJPEGEncoder reports active ISA (\(FastJPEGEncoder.activeISA))")

        let w = 128, h = 96
        let stride = w * 4 + 32 // padded stride
        var bgra = [UInt8](repeating: 0, count: stride * h)
        for y in 0..<h {
            for x in 0..<w {
                let o = y * stride + x * 4
                bgra[o] = UInt8((x * 2) & 0xFF)
                bgra[o + 1] = UInt8((y * 2) & 0xFF)
                bgra[o + 2] = UInt8(((x + y)) & 0xFF)
                bgra[o + 3] = 255
            }
        }

        let enc = FastJPEGEncoder()
        let jpg420 = bgra.withUnsafeBufferPointer { buf in
            enc.encodeRaw(
                baseAddress: buf.baseAddress!,
                width: w, height: h, stride: stride,
                pixelFormat: .bgra,
                options: .init(quality: 80, subsampling: .yuv420, optimizeCoding: true)
            )
        }
        expect(jpg420 != nil && jpg420!.count > 100, "FastJPEGEncoder encodes padded BGRA 4:2:0 opt")
        if let d = jpg420 {
            expect(d[0] == 0xFF && d[1] == 0xD8 && d[d.count - 2] == 0xFF && d[d.count - 1] == 0xD9, "valid JPEG SOI/EOI markers")
            let src = CGImageSourceCreateWithData(d as CFData, nil)
            let decoded = src.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            expect(decoded?.width == w && decoded?.height == h, "ImageIO decodes fastlibjpeg output cleanly")
        }

        // Strided sub-rect tile encode at offset (16, 16), size (64, 48).
        let jpg444 = bgra.withUnsafeBufferPointer { buf in
            enc.encodeRaw(
                baseAddress: buf.baseAddress!.advanced(by: 16 * stride + 16 * 4),
                width: 64, height: 48, stride: stride,
                pixelFormat: .bgra,
                options: .init(quality: 85, subsampling: .yuv444, optimizeCoding: true)
            )
        }
        if let d = jpg444, let src = CGImageSourceCreateWithData(d as CFData, nil),
           let decoded = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            expect(decoded.width == 64 && decoded.height == 48, "strided sub-rect 4:4:4 tile decodes to 64x48")
        } else {
            expect(false, "strided sub-rect 4:4:4 tile decode")
        }

        // CVPixelBuffer direct path.
        var pb: CVPixelBuffer?
        let rc = CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, nil, &pb)
        expect(rc == kCVReturnSuccess && pb != nil, "create CVPixelBuffer for TileDiffEncoder")
        if let pb {
            let td = TileDiffEncoder(config: .init(cols: 4, rows: 4, maxWidth: 128, coalesceTiles: true, useDirtyRects: false))
            let pkt1 = td.encode(pixelBuffer: pb)
            expect(pkt1?.first == RemoteBinaryType.fullJPEG.rawValue, "TileDiffEncoder CVPixelBuffer first frame is fullJPEG")
            let pktIdle = td.encode(pixelBuffer: pb)
            expect(pktIdle == nil, "TileDiffEncoder CVPixelBuffer idle returns nil")

            // Modify two adjacent horizontal tiles (0,0) and (1,0) -> should coalesce into 1 rect of width 64.
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) {
                let s = CVPixelBufferGetBytesPerRow(pb)
                for y in 0..<24 {
                    for x in 0..<64 {
                        let o = y * s + x * 4
                        let v: UInt8 = ((x / 2 + y / 2) % 2 == 0) ? 240 : 15
                        base[o] = v; base[o + 1] = 255 &- v; base[o + 2] = v; base[o + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            let pkt2 = td.encode(pixelBuffer: pb)
            expect(pkt2?.first == RemoteBinaryType.tilePatch.rawValue, "TileDiffEncoder CVPixelBuffer edit emits tilePatch")
            if let p = pkt2, p.count >= 12 {
                let count = p[3]
                let tw = (UInt16(p[8]) << 8) | UInt16(p[9])
                expect(count == 1 && tw == 64, "adjacent horizontal dirty tiles coalesce into 1 rect (count=\(count), tw=\(tw))")
            }
        }
    }

    static func testStateStoreCache() async {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("glide-cache-\(UUID().uuidString)")
        let store = StateStore(baseDirectory: tmp)
        var cfg = await store.loadConfig()
        expect(cfg.maxImageWidth > 0, "StateStore loads default config")
        cfg.maxImageWidth = 912
        try? await store.saveConfig(cfg)
        let reloaded = await store.loadConfig()
        expect(reloaded.maxImageWidth == 912, "StateStore cache reflects saved config")
        // Verify another instance reading disk sees the same update.
        let store2 = StateStore(baseDirectory: tmp)
        let fromDisk = await store2.loadConfig()
        expect(fromDisk.maxImageWidth == 912, "StateStore persists updated config to disk")
        try? FileManager.default.removeItem(at: tmp)
    }

    static func testVideoToolboxEncoder() {
        final class Collector: @unchecked Sendable {
            let lock = NSLock()
            var packets: [Data] = []
            func add(_ d: Data) { lock.withLock { packets.append(d) } }
        }
        let col = Collector()
        let enc = VideoToolboxEncoder()
        enc.setPacketHandler { col.add($0) }

        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA, nil, &pb)
        guard status == kCVReturnSuccess, let buf = pb else {
            expect(false, "CVPixelBufferCreate failed")
            return
        }
        CVPixelBufferLockBaseAddress(buf, [])
        if let base = CVPixelBufferGetBaseAddress(buf) {
            memset(base, 0x40, CVPixelBufferGetBytesPerRow(buf) * 180)
        }
        CVPixelBufferUnlockBaseAddress(buf, [])

        enc.encode(pixelBuffer: buf, pts: CMTime(value: 1, timescale: 30), maxWidth: 320, fps: 30, bitrate: 500_000, codec: .h264)
        enc.flush()

        let pkts = col.lock.withLock { col.packets }
        expect(pkts.contains { $0.first == RemoteBinaryType.videoConfig.rawValue }, "VideoToolbox emitted 0x03 avcC config")
        expect(pkts.contains { $0.first == RemoteBinaryType.videoChunk.rawValue && $0.count > 6 && ($0[1] & 1) == 1 }, "VideoToolbox emitted 0x04 H.264 keyframe")
        enc.invalidate()
    }

    static func testConfigBackwardCompat() {
        let legacy = "{\"provider\":\"ollama:qwen2.5:3b\",\"allowCloud\":false}"
        let decoded = try? JSONDecoder().decode(GlideConfig.self, from: Data(legacy.utf8))
        expect(decoded?.remoteEnabled == false && decoded?.remoteBindHost == "127.0.0.1" && decoded?.remotePort == 7842 && decoded?.remoteDefaultTier == "tiles", "legacy config decodes with remote defaults")
    }

    static func testRemoteServerRejectsWildcard() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("glide-remote-test-\(UUID().uuidString)")
        let dispatcher = DaemonDispatcher(engine: EscalationEngine(store: StateStore(baseDirectory: tmp)))
        let srv = RemoteServer(dispatcher: dispatcher, overrideToken: "TEST-1234-ABCD")
        var threw = false
        do {
            try srv.start(bindHost: "0.0.0.0", port: 7843)
            srv.stop()
        } catch {
            threw = true
        }
        expect(threw, "RemoteServer refuses to bind 0.0.0.0")
        try? FileManager.default.removeItem(at: tmp)
    }
}
