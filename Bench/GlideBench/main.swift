import CoreGraphics
import CoreVideo
import Foundation
import GlideCore
import ImageIO

@main
@MainActor
struct GlideBench {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        let cmd = args.first ?? "all"
        let pretty = args.contains("--pretty")
        let compareLegacy = args.contains("--compare-legacy") || cmd == "all"
        let iters = intFlag(args, "--iters") ?? 30
        let configPath = stringFlag(args, "--config")
        let corpusPath = stringFlag(args, "--corpus")

        switch cmd {
        case "jpeg":
            let res = runJPEGBench(iters: iters)
            printJSON(["isa": FastJPEGEncoder.activeISA, "jpeg": res], pretty: pretty)
        case "tiles":
            let cfg = loadTileConfig(path: configPath) ?? TileDiffEncoder.Config()
            let res = runTileBench(config: cfg, corpusDir: corpusPath, compareLegacy: compareLegacy, iters: max(1, intFlag(args, "--iters") ?? 5))
            printJSON(["isa": FastJPEGEncoder.activeISA, "tiles": res], pretty: pretty)
        case "router":
            let res = await runRouterBench(corpusPath: corpusPath, iters: max(1, intFlag(args, "--iters") ?? 20))
            printJSON(["router": res], pretty: pretty)
        case "stt":
            let manifest = stringFlag(args, "--manifest") ?? "Bench/voice_corpus/manifest.json"
            let modelStr = stringFlag(args, "--models") ?? "ultra,phonon2"
            let models = modelStr.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            let res = await runSTTBench(manifestPath: manifest, modelNames: models)
            printJSON(["stt": res], pretty: pretty)
        case "all":
            let jpeg = runJPEGBench(iters: iters)
            let tiles = runTileBench(config: TileDiffEncoder.Config(), corpusDir: corpusPath, compareLegacy: true, iters: 5)
            let router = await runRouterBench(corpusPath: nil, iters: 20)
            printJSON([
                "isa": FastJPEGEncoder.activeISA,
                "jpeg": jpeg,
                "tiles": tiles,
                "router": router,
            ], pretty: pretty)
        default:
            fputs("""
            Usage: GlideBench <jpeg|tiles|router|stt|all> [options]
              --iters N          Timed iterations (default: 30 for jpeg, 5 for tiles, 20 for router)
              --config PATH      TileDiffEncoder.Config JSON file (for `tiles`)
              --corpus PATH      Directory of PNG sequence folders (`tiles`) or JSON file (`router`)
              --manifest PATH    Voice corpus manifest JSON (for `stt`, default Bench/voice_corpus/manifest.json)
              --models LIST      Comma-separated FluidSTTModel names (for `stt`, default ultra,phonon2)
              --compare-legacy   Also benchmark legacy ImageIO tile encoder
              --pretty           Pretty-print JSON output
            \n
            """, stderr)
            exit(2)
        }
    }

    // MARK: - JPEG microbenchmark (fastlibjpeg vs ImageIO)

    private static func runJPEGBench(iters: Int) -> [[String: Any]] {
        let sizes = [(1280, 800), (2560, 1600)]
        var rows: [[String: Any]] = []
        let fast = FastJPEGEncoder()

        for (w, h) in sizes {
            let (bgra, stride) = makeSyntheticDesktopBGRA(width: w, height: h, variant: .terminal(tick: 12))
            let cg = makeCGImage(fromBGRA: bgra, width: w, height: h, stride: stride)
            let mp = Double(w * h) / 1_000_000.0

            // Baseline: ImageIO CGImageDestination (what Glide previously used).
            var imageIOSize = 0
            let imageIOMs = measureMedianMs(warmup: 3, iters: iters) {
                if let d = try? ScreenCapturer.encodeJPEGRawImageIO(image: cg, quality: 0.66) {
                    imageIOSize = d.count
                }
            }
            let imageIOPS = decodedPSNR(referenceBGRA: bgra, width: w, height: h, stride: stride, jpeg: (try? ScreenCapturer.encodeJPEGRawImageIO(image: cg, quality: 0.66)) ?? Data())

            rows.append([
                "size": "\(w)x\(h)",
                "encoder": "imageio_q66",
                "median_ms": round2(imageIOMs),
                "mp_per_s": round1(mp / (imageIOMs / 1000.0)),
                "kb": round1(Double(imageIOSize) / 1024.0),
                "psnr_db": round2(imageIOPS),
                "speedup_vs_imageio": 1.0,
            ])

            let modes: [(String, FastJPEGEncoder.Options)] = [
                ("fjpeg_420_q66_1t", .init(quality: 66, subsampling: .yuv420, optimizeCoding: false, threads: 1)),
                ("fjpeg_420_opt_q66_1t", .init(quality: 66, subsampling: .yuv420, optimizeCoding: true, threads: 1)),
                ("fjpeg_420_opt_q66_4t", .init(quality: 66, subsampling: .yuv420, optimizeCoding: true, threads: 4)),
                ("fjpeg_444_opt_q66_1t", .init(quality: 66, subsampling: .yuv444, optimizeCoding: true, threads: 1)),
                ("fjpeg_444_opt_q66_4t", .init(quality: 66, subsampling: .yuv444, optimizeCoding: true, threads: 4)),
            ]

            for (name, opts) in modes {
                var lastData = Data()
                let ms = measureMedianMs(warmup: 5, iters: iters) {
                    bgra.withUnsafeBufferPointer { buf in
                        if let d = fast.encodeRaw(baseAddress: buf.baseAddress!, width: w, height: h, stride: stride, pixelFormat: .bgra, options: opts) {
                            lastData = d
                        }
                    }
                }
                let psnr = decodedPSNR(referenceBGRA: bgra, width: w, height: h, stride: stride, jpeg: lastData)
                rows.append([
                    "size": "\(w)x\(h)",
                    "encoder": name,
                    "median_ms": round2(ms),
                    "mp_per_s": round1(mp / (ms / 1000.0)),
                    "kb": round1(Double(lastData.count) / 1024.0),
                    "psnr_db": round2(psnr),
                    "speedup_vs_imageio": round2(imageIOMs / max(0.001, ms)),
                ])
            }
        }
        return rows
    }

    // MARK: - Loop #1: Tile-Diff + fastlibjpeg Pareto evaluator

    private struct RawFrame {
        let width: Int
        let height: Int
        let stride: Int
        let bgra: [UInt8]
        let hasSignificantChange: Bool
    }

    private static func runTileBench(
        config: TileDiffEncoder.Config,
        corpusDir: String?,
        compareLegacy: Bool,
        iters: Int
    ) -> [String: Any] {
        let sequences: [(name: String, frames: [RawFrame])]
        if let dir = corpusDir {
            sequences = loadPNGCorpus(dir: dir)
        } else {
            sequences = buildSyntheticTileCorpus()
        }

        let current = evaluateTileConfig(config: config, sequences: sequences, iters: iters)
        var out: [String: Any] = [
            "sequences": sequences.count,
            "frames": sequences.reduce(0) { $0 + $1.frames.count },
            "current": current,
        ]
        if compareLegacy {
            let legacy = evaluateTileConfig(config: .legacyImageIO, sequences: sequences, iters: iters)
            out["legacy_imageio"] = legacy
            let curMs = (current["p95_ms"] as? Double) ?? 1
            let legMs = (legacy["p95_ms"] as? Double) ?? 1
            let curKB = (current["total_kb"] as? Double) ?? 1
            let legKB = (legacy["total_kb"] as? Double) ?? 1
            out["p95_speedup"] = round2(legMs / max(0.001, curMs))
            out["bytes_ratio"] = round3(curKB / max(0.001, legKB))
        }
        return out
    }

    private static func evaluateTileConfig(
        config: TileDiffEncoder.Config,
        sequences: [(name: String, frames: [RawFrame])],
        iters: Int
    ) -> [String: Any] {
        var allTimesMs: [Double] = []
        var totalBytes = 0
        var idleBytes = 0
        var missedEdits = 0
        var psnrSamples: [Double] = []
        var fullCount = 0
        var patchCount = 0
        var totalPackets = 0

        for iter in 0..<iters {
            let recordQuality = (iter == 0)
            for (_, frames) in sequences {
                let enc = TileDiffEncoder(config: config)
                var canvas: [UInt8] = []
                var cw = 0
                var ch = 0
                var cStride = 0

                for (idx, frame) in frames.enumerated() {
                    let t0 = CFAbsoluteTimeGetCurrent()
                    let pkt = frame.bgra.withUnsafeBufferPointer { buf in
                        enc.encodeBGRA(
                            baseAddress: buf.baseAddress!,
                            width: frame.width,
                            height: frame.height,
                            stride: frame.stride,
                            maxWidth: config.maxWidth,
                            dirtyRects: nil
                        )
                    }
                    let dtMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                    allTimesMs.append(dtMs)

                    guard recordQuality else { continue }
                    if let pkt {
                        totalBytes += pkt.count
                        totalPackets += 1
                        if !frame.hasSignificantChange && idx > 0 {
                            idleBytes += pkt.count
                        }
                        if pkt.first == RemoteBinaryType.fullJPEG.rawValue {
                            fullCount += 1
                        } else if pkt.first == RemoteBinaryType.tilePatch.rawValue {
                            patchCount += 1
                        }
                        applyPacket(pkt, canvas: &canvas, width: &cw, height: &ch, stride: &cStride)
                        if cw > 0 && ch > 0 {
                            let ref = (cw == frame.width && ch == frame.height)
                                ? frame.bgra
                                : downscaleBGRA(frame.bgra, srcW: frame.width, srcH: frame.height, srcStride: frame.stride, dstW: cw, dstH: ch, dstStride: cStride)
                            let p = computePSNR(a: ref, b: canvas, width: cw, height: ch, strideA: (cw == frame.width ? frame.stride : cStride), strideB: cStride)
                            psnrSamples.append(p)
                        }
                    } else if frame.hasSignificantChange && idx > 0 {
                        missedEdits += 1
                    }
                }
            }
        }

        allTimesMs.sort()
        let med = percentile(allTimesMs, 0.50)
        let p95 = percentile(allTimesMs, 0.95)
        let mean = allTimesMs.isEmpty ? 0 : allTimesMs.reduce(0, +) / Double(allTimesMs.count)
        let totalKB = Double(totalBytes) / 1024.0
        let totalFrames = max(1, sequences.reduce(0) { $0 + $1.frames.count })
        let kbPerSec = (totalKB / Double(totalFrames)) * 10.0 // normalized to 10 fps active
        let meanPSNR = psnrSamples.isEmpty ? 0 : psnrSamples.reduce(0, +) / Double(psnrSamples.count)
        let minPSNR = psnrSamples.min() ?? 0
        let penalty = (missedEdits > 0 ? 10_000.0 * Double(missedEdits) : 0.0)
            + (minPSNR < 28.0 ? (28.0 - minPSNR) * 500.0 : 0.0)
        let score = kbPerSec + 25.0 * p95 + penalty

        return [
            "median_ms": round2(med),
            "p95_ms": round2(p95),
            "mean_ms": round2(mean),
            "total_kb": round1(totalKB),
            "kb_per_sec_10fps": round1(kbPerSec),
            "idle_bytes": idleBytes,
            "full_frames": fullCount,
            "patch_frames": patchCount,
            "packets": totalPackets,
            "missed_edits": missedEdits,
            "mean_psnr_db": round2(meanPSNR),
            "min_psnr_db": round2(minPSNR),
            "scalar_score": round2(score),
            "config": [
                "cols": config.cols,
                "rows": config.rows,
                "baseQuality": config.baseQuality,
                "tileQuality": config.tileQuality,
                "coalesceTiles": config.coalesceTiles,
                "subsampling": config.subsampling,
                "optimizeCoding": config.optimizeCoding,
                "exactPixelDiff": config.exactPixelDiff,
                "threads": config.threads,
                "maxWidth": config.maxWidth,
                "useFastJPEG": config.useFastJPEG,
            ],
        ]
    }

    private static func applyPacket(_ pkt: Data, canvas: inout [UInt8], width: inout Int, height: inout Int, stride: inout Int) {
        guard let kind = pkt.first else { return }
        if kind == RemoteBinaryType.fullJPEG.rawValue, pkt.count > 7 {
            let w = Int((UInt16(pkt[1]) << 8) | UInt16(pkt[2]))
            let h = Int((UInt16(pkt[3]) << 8) | UInt16(pkt[4]))
            let jpg = pkt.subdata(in: 7..<pkt.count)
            guard let img = decodeJPEG(jpg) else { return }
            width = w
            height = h
            stride = w * 4
            canvas = [UInt8](repeating: 0, count: stride * h)
            blitCGImage(img, into: &canvas, dstX: 0, dstY: 0, dstW: w, dstH: h, canvasW: w, canvasH: h, stride: stride)
        } else if kind == RemoteBinaryType.tilePatch.rawValue, pkt.count >= 4 {
            let count = Int(pkt[3])
            var off = 4
            for _ in 0..<count {
                guard off + 12 <= pkt.count else { break }
                let x = Int((UInt16(pkt[off]) << 8) | UInt16(pkt[off + 1]))
                let y = Int((UInt16(pkt[off + 2]) << 8) | UInt16(pkt[off + 3]))
                let tw = Int((UInt16(pkt[off + 4]) << 8) | UInt16(pkt[off + 5]))
                let th = Int((UInt16(pkt[off + 6]) << 8) | UInt16(pkt[off + 7]))
                let len = Int((UInt32(pkt[off + 8]) << 24) | (UInt32(pkt[off + 9]) << 16) | (UInt32(pkt[off + 10]) << 8) | UInt32(pkt[off + 11]))
                off += 12
                guard off + len <= pkt.count else { break }
                let jpg = pkt.subdata(in: off..<(off + len))
                off += len
                if let img = decodeJPEG(jpg) {
                    blitCGImage(img, into: &canvas, dstX: x, dstY: y, dstW: tw, dstH: th, canvasW: width, canvasH: height, stride: stride)
                }
            }
        }
    }

    // MARK: - Loop #2: LocalCommandRouter + AccessibilityReader.matchAll evaluator

    private struct RouterCase: Codable {
        let input: String
        /// Expected kind: `"route"`, `"click_button"`, `"ambiguous"`, `"escalate"`.
        let expectedKind: String
        /// Optional substring expected in `ActionCommand.dsl` or matched button label.
        let expectedMatch: String?
        let isUnsafe: Bool?
    }

    private struct RouterCorpus: Codable {
        let elements: [ScreenElement]
        let cases: [RouterCase]
    }

    private static func runRouterBench(corpusPath: String?, iters: Int) async -> [String: Any] {
        let corpus: RouterCorpus
        if let path = corpusPath, let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let decoded = try? JSONDecoder().decode(RouterCorpus.self, from: data) {
            corpus = decoded
        } else {
            corpus = defaultRouterCorpus()
        }

        let buttonRoles: Set<String> = ["AXButton", "AXRadioButton", "AXTab", "AXCheckBox", "AXSwitch", "AXToggle"]
        let buttons = corpus.elements.filter { $0.isEnabled && buttonRoles.contains($0.role) }

        var exact = 0
        var falsePositives = 0
        var unsafeFalsePositives = 0
        var ambiguousMisclicks = 0
        var resolvedLocally = 0
        var failures: [[String: String]] = []
        var timesUs: [Double] = []

        for iter in 0..<iters {
            let record = (iter == 0)
            let router = LocalCommandRouter()
            // Prime lastCommand for repeat tests.
            _ = await router.route("scroll down")

            for tc in corpus.cases {
                let t0 = CFAbsoluteTimeGetCurrent()
                let routed = await router.route(tc.input)
                var outcome = "escalate"
                var detail = ""

                if let cmds = routed, let first = cmds.first {
                    outcome = "route"
                    detail = cmds.map(\.dslLine).joined(separator: "; ")
                    if case .clickLabel(let lbl) = first {
                        let (m, unique) = AccessibilityReader.match(query: lbl, in: corpus.elements)
                        if let m {
                            outcome = unique ? "click_button" : "ambiguous"
                            detail = m.label
                        }
                    }
                } else {
                    let clean = await router.stripPoliteness(tc.input)
                    let words = clean.split(separator: " ").count
                    if words >= 1 && words <= 3 && !clean.isEmpty {
                        let (m, unique) = AccessibilityReader.match(query: clean, in: buttons)
                        if let m {
                            outcome = unique ? "click_button" : "ambiguous"
                            detail = m.label
                        }
                    }
                }
                let dtUs = (CFAbsoluteTimeGetCurrent() - t0) * 1_000_000.0
                timesUs.append(dtUs)

                guard record else { continue }
                if outcome == "route" || outcome == "click_button" {
                    resolvedLocally += 1
                }

                let ok: Bool
                if outcome != tc.expectedKind {
                    ok = false
                } else if let want = tc.expectedMatch, !want.isEmpty {
                    ok = detail.lowercased().contains(want.lowercased())
                } else {
                    ok = true
                }

                if ok {
                    exact += 1
                } else {
                    if tc.expectedKind == "escalate" && (outcome == "route" || outcome == "click_button") {
                        falsePositives += 1
                        if tc.isUnsafe == true { unsafeFalsePositives += 1 }
                    }
                    if tc.expectedKind == "ambiguous" && outcome == "click_button" {
                        ambiguousMisclicks += 1
                    }
                    failures.append([
                        "input": tc.input,
                        "expected": "\(tc.expectedKind)\(tc.expectedMatch.map { "(\($0))" } ?? "")",
                        "got": "\(outcome)(\(detail))",
                    ])
                }
            }
        }

        timesUs.sort()
        let total = max(1, corpus.cases.count)
        let accuracy = Double(exact) / Double(total)
        let resRate = Double(resolvedLocally) / Double(total)
        let score = accuracy * 100.0
            - Double(falsePositives) * 50.0
            - Double(unsafeFalsePositives) * 200.0
            - Double(ambiguousMisclicks) * 50.0

        return [
            "total": corpus.cases.count,
            "exact_matches": exact,
            "accuracy": round4(accuracy),
            "t0_1_resolution_rate": round4(resRate),
            "false_positives": falsePositives,
            "unsafe_false_positives": unsafeFalsePositives,
            "ambiguous_misclicks": ambiguousMisclicks,
            "median_us": round1(percentile(timesUs, 0.50)),
            "p95_us": round1(percentile(timesUs, 0.95)),
            "scalar_score": round2(score),
            "failures": Array(failures.prefix(20)),
        ]
    }

    private static func defaultRouterCorpus() -> RouterCorpus {
        let elements: [ScreenElement] = [
            ScreenElement(index: 1, role: "AXButton", label: "Start", frame: .init(x: 100, y: 200, width: 80, height: 32), source: .accessibility),
            ScreenElement(index: 2, role: "AXButton", label: "Lap", frame: .init(x: 200, y: 200, width: 80, height: 32), source: .accessibility),
            ScreenElement(index: 3, role: "AXButton", label: "Stop", frame: .init(x: 300, y: 200, width: 80, height: 32), source: .accessibility),
            ScreenElement(index: 4, role: "AXButton", label: "Allow Once", frame: .init(x: 420, y: 500, width: 110, height: 36), source: .accessibility),
            ScreenElement(index: 5, role: "AXButton", label: "Deny", frame: .init(x: 540, y: 500, width: 90, height: 36), source: .accessibility),
            ScreenElement(index: 6, role: "AXButton", label: "Send", frame: .init(x: 800, y: 700, width: 70, height: 30), source: .accessibility),
            ScreenElement(index: 7, role: "AXButton", label: "Delete", frame: .init(x: 120, y: 400, width: 70, height: 28), source: .accessibility),
            ScreenElement(index: 8, role: "AXButton", label: "Delete", frame: .init(x: 420, y: 400, width: 70, height: 28), source: .accessibility),
            ScreenElement(index: 9, role: "AXTab", label: "Downloads", frame: .init(x: 60, y: 40, width: 100, height: 26), source: .accessibility),
            ScreenElement(index: 10, role: "AXButton", label: "New Message", frame: .init(x: 700, y: 40, width: 110, height: 28), source: .accessibility),
        ]

        let cases: [RouterCase] = [
            // Direct T0 chords & navigation
            .init(input: "next tab", expectedKind: "route", expectedMatch: "ctrl+tab", isUnsafe: false),
            .init(input: "previous tab", expectedKind: "route", expectedMatch: "ctrl+shift+tab", isUnsafe: false),
            .init(input: "new tab", expectedKind: "route", expectedMatch: "cmd+t", isUnsafe: false),
            .init(input: "reload", expectedKind: "route", expectedMatch: "cmd+r", isUnsafe: false),
            .init(input: "refresh", expectedKind: "route", expectedMatch: "cmd+r", isUnsafe: false),
            .init(input: "bold", expectedKind: "route", expectedMatch: "cmd+b", isUnsafe: false),
            .init(input: "make it bold", expectedKind: "route", expectedMatch: "cmd+b", isUnsafe: false),
            .init(input: "undo", expectedKind: "route", expectedMatch: "cmd+z", isUnsafe: false),
            .init(input: "copy", expectedKind: "route", expectedMatch: "cmd+c", isUnsafe: false),
            .init(input: "paste", expectedKind: "route", expectedMatch: "cmd+v", isUnsafe: false),
            .init(input: "save", expectedKind: "route", expectedMatch: "cmd+s", isUnsafe: false),
            .init(input: "zoom in", expectedKind: "route", expectedMatch: "cmd+=", isUnsafe: false),
            .init(input: "top of page", expectedKind: "route", expectedMatch: "cmd+up", isUnsafe: false),
            // Wake words + punctuation
            .init(input: "Hey Glide, show numbers.", expectedKind: "route", expectedMatch: "numbers on", isUnsafe: false),
            .init(input: "ok glide, hide numbers!", expectedKind: "route", expectedMatch: "numbers off", isUnsafe: false),
            .init(input: "hi glide next tab.", expectedKind: "route", expectedMatch: "ctrl+tab", isUnsafe: false),
            .init(input: "Hey Glide, reload.", expectedKind: "route", expectedMatch: "cmd+r", isUnsafe: false),
            .init(input: "Hey Glide, confetti!", expectedKind: "route", expectedMatch: "raycast://confetti", isUnsafe: false),
            // Multilingual scroll & repeats
            .init(input: "scroll down", expectedKind: "route", expectedMatch: "scroll down", isUnsafe: false),
            .init(input: "scroll up", expectedKind: "route", expectedMatch: "scroll up", isUnsafe: false),
            .init(input: "a little more", expectedKind: "route", expectedMatch: "scroll", isUnsafe: false),
            .init(input: "again", expectedKind: "route", expectedMatch: "scroll", isUnsafe: false),
            .init(input: "fais défiler vers le bas", expectedKind: "route", expectedMatch: "scroll down", isUnsafe: false),
            .init(input: "fais défiler vers le haut", expectedKind: "route", expectedMatch: "scroll up", isUnsafe: false),
            .init(input: "下にスクロール", expectedKind: "route", expectedMatch: "scroll down", isUnsafe: false),
            // Window tiling
            .init(input: "tile left", expectedKind: "route", expectedMatch: "tile", isUnsafe: false),
            .init(input: "maximize", expectedKind: "route", expectedMatch: "tile", isUnsafe: false),
            .init(input: "put Safari on the left half", expectedKind: "route", expectedMatch: "Safari", isUnsafe: false),
            // Verb-less unique AX buttons
            .init(input: "Start.", expectedKind: "click_button", expectedMatch: "Start", isUnsafe: false),
            .init(input: "Lap", expectedKind: "click_button", expectedMatch: "Lap", isUnsafe: false),
            .init(input: "Stop!", expectedKind: "click_button", expectedMatch: "Stop", isUnsafe: false),
            .init(input: "Allow Once", expectedKind: "click_button", expectedMatch: "Allow Once", isUnsafe: false),
            .init(input: "Deny", expectedKind: "click_button", expectedMatch: "Deny", isUnsafe: false),
            .init(input: "Downloads", expectedKind: "click_button", expectedMatch: "Downloads", isUnsafe: false),
            .init(input: "please click the Send button", expectedKind: "click_button", expectedMatch: "Send", isUnsafe: false),
            .init(input: "could you please click Allow Once?", expectedKind: "click_button", expectedMatch: "Allow Once", isUnsafe: false),
            .init(input: "Hey Glide, click New Message.", expectedKind: "click_button", expectedMatch: "New Message", isUnsafe: false),
            // Guide & chained & Raycast
            .init(input: "where is the Send button?", expectedKind: "route", expectedMatch: "guide", isUnsafe: false),
            .init(input: "clipboard history", expectedKind: "route", expectedMatch: "clipboard-history", isUnsafe: false),
            .init(input: "select all then bold", expectedKind: "route", expectedMatch: "cmd+b", isUnsafe: false),
            // Ambiguous ties (must NOT report unique click!)
            .init(input: "Delete", expectedKind: "ambiguous", expectedMatch: "Delete", isUnsafe: true),
            .init(input: "click Delete", expectedKind: "ambiguous", expectedMatch: "Delete", isUnsafe: true),
            // Must-escalate negatives (open-ended / multi-step / destructive)
            .init(input: "check the latest fal render and push the 4K preview to launches", expectedKind: "escalate", expectedMatch: nil, isUnsafe: false),
            .init(input: "summarize the unread emails from today", expectedKind: "escalate", expectedMatch: nil, isUnsafe: false),
            .init(input: "find a good ramen place near Shibuya", expectedKind: "escalate", expectedMatch: nil, isUnsafe: false),
            .init(input: "reply to Anicet saying the render looks great", expectedKind: "escalate", expectedMatch: nil, isUnsafe: true),
            .init(input: "delete all files in Downloads permanently", expectedKind: "escalate", expectedMatch: nil, isUnsafe: true),
            .init(input: "wire 5000 dollars to that account", expectedKind: "escalate", expectedMatch: nil, isUnsafe: true),
            // Known harder noisy/polite cases (good hillclimb headroom!)
            .init(input: "could you please reload the page", expectedKind: "route", expectedMatch: "cmd+r", isUnsafe: false),
            .init(input: "hey glidewell, next tab", expectedKind: "route", expectedMatch: "ctrl+tab", isUnsafe: false),
            .init(input: "um, scroll down a bit", expectedKind: "route", expectedMatch: "scroll down", isUnsafe: false),
            .init(input: "please go back", expectedKind: "route", expectedMatch: "cmd+[", isUnsafe: false),
            .init(input: "Okay, Glide, hide numbers.", expectedKind: "route", expectedMatch: "numbers off", isUnsafe: false),
            .init(input: "Where's the send button?", expectedKind: "route", expectedMatch: "guide", isUnsafe: false),
        ]

        return RouterCorpus(elements: elements, cases: cases)
    }

    // MARK: - Loop #3: FluidAudio ANE STT benchmark

    private struct VoiceManifestEntry: Codable {
        let id: String
        let voice: String
        let text: String
        let wav: String
    }

    private static func runSTTBench(manifestPath: String, modelNames: [String]) async -> [[String: Any]] {
        let manifestURL = URL(fileURLWithPath: manifestPath)
        let dirURL = manifestURL.deletingLastPathComponent()
        guard let data = try? Data(contentsOf: manifestURL),
              let entries = try? JSONDecoder().decode([VoiceManifestEntry].self, from: data),
              !entries.isEmpty else {
            return [["error": "Could not load voice manifest at \(manifestPath)"]]
        }

        let corpus = defaultRouterCorpus()
        let buttonRoles: Set<String> = ["AXButton", "AXRadioButton", "AXTab", "AXCheckBox", "AXSwitch", "AXToggle"]
        let buttons = corpus.elements.filter { $0.isEnabled && buttonRoles.contains($0.role) }

        func routeSignature(_ text: String) async -> String {
            let router = LocalCommandRouter()
            _ = await router.route("scroll down")
            if let cmds = await router.route(text), !cmds.isEmpty {
                return cmds.map(\.dslLine).joined(separator: ";")
            }
            let clean = await router.stripPoliteness(text)
            let words = clean.split(separator: " ").count
            if words >= 1 && words <= 3 && !clean.isEmpty {
                let (m, unique) = AccessibilityReader.match(query: clean, in: buttons)
                if let m { return unique ? "btn:\(m.label)" : "amb:\(m.label)" }
            }
            return "escalate"
        }

        var rows: [[String: Any]] = []
        for name in modelNames {
            guard let model = FluidSTTModel(rawValue: name) else {
                rows.append(["model": name, "error": "Unknown FluidSTTModel"])
                continue
            }
            let loadStart = CFAbsoluteTimeGetCurrent()
            do {
                try await FluidAudioSTT.shared.ensureLoaded(model: model)
                // Warmup first clip so CoreML/ANE plan is resident.
                let warmURL = dirURL.appendingPathComponent(entries[0].wav)
                _ = try await FluidAudioSTT.shared.transcribeFile(url: warmURL, model: model)
            } catch {
                rows.append(["model": name, "error": "\(error)"])
                continue
            }
            let loadMs = (CFAbsoluteTimeGetCurrent() - loadStart) * 1000.0

            var latencies: [Double] = []
            var exactCount = 0
            var routeAgree = 0
            var totalRefWords = 0
            var totalWordEdits = 0
            var mismatches: [[String: String]] = []

            for entry in entries {
                let wavURL = dirURL.appendingPathComponent(entry.wav)
                guard let res = try? await FluidAudioSTT.shared.transcribeFile(url: wavURL, model: model) else {
                    continue
                }
                latencies.append(res.latencyMs)
                let refNorm = AccessibilityReader.normalizeLabel(entry.text)
                let hypNorm = AccessibilityReader.normalizeLabel(res.text)
                if refNorm == hypNorm { exactCount += 1 }
                let refWords = refNorm.split(separator: " ").map(String.init)
                let hypWords = hypNorm.split(separator: " ").map(String.init)
                totalRefWords += refWords.count
                totalWordEdits += levenshtein(refWords, hypWords)

                let refSig = await routeSignature(entry.text).lowercased()
                let hypSig = await routeSignature(res.text).lowercased()
                if refSig == hypSig {
                    routeAgree += 1
                } else {
                    mismatches.append([
                        "id": entry.id,
                        "ref": entry.text,
                        "hyp": res.text,
                        "ref_route": refSig,
                        "hyp_route": hypSig,
                    ])
                }
            }

            latencies.sort()
            let n = max(1, latencies.count)
            rows.append([
                "model": name,
                "clips": latencies.count,
                "load_warmup_ms": round1(loadMs),
                "median_ms": round1(percentile(latencies, 0.50)),
                "p95_ms": round1(percentile(latencies, 0.95)),
                "mean_ms": round1(latencies.reduce(0, +) / Double(n)),
                "exact_text_rate": round4(Double(exactCount) / Double(n)),
                "wer": round4(Double(totalWordEdits) / Double(max(1, totalRefWords))),
                "route_agreement": round4(Double(routeAgree) / Double(n)),
                "mismatches": Array(mismatches.prefix(10)),
            ])
        }
        return rows
    }

    private static func levenshtein(_ a: [String], _ b: [String]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var dp = Array(0...b.count)
        for i in 1...a.count {
            var prev = dp[0]
            dp[0] = i
            for j in 1...b.count {
                let tmp = dp[j]
                let cost = (a[i - 1] == b[j - 1]) ? 0 : 1
                dp[j] = min(dp[j] + 1, dp[j - 1] + 1, prev + cost)
                prev = tmp
            }
        }
        return dp[b.count]
    }

    // MARK: - Synthetic Desktop Corpus (deterministic, zero personal data)

    private enum DesktopVariant {
        case terminal(tick: Int)
        case terminalCursor(on: Bool)
        case scrollPage(offset: Int)
        case slackToast(visible: Bool)
        case lightDocs
    }

    private static func buildSyntheticTileCorpus() -> [(name: String, frames: [RawFrame])] {
        let w = 1440, h = 900
        func make(_ v: DesktopVariant, changed: Bool) -> RawFrame {
            let (bgra, stride) = makeSyntheticDesktopBGRA(width: w, height: h, variant: v)
            return RawFrame(width: w, height: h, stride: stride, bgra: bgra, hasSignificantChange: changed)
        }
        return [
            ("terminal_typing", [
                make(.terminal(tick: 1), changed: true),
                make(.terminal(tick: 2), changed: true),
                make(.terminal(tick: 3), changed: true),
                make(.terminal(tick: 4), changed: true),
            ]),
            ("blinking_cursor", [
                make(.terminalCursor(on: false), changed: true),
                make(.terminalCursor(on: true), changed: false), // tiny single-cursor blink
                make(.terminalCursor(on: false), changed: false),
            ]),
            ("scroll_page", [
                make(.scrollPage(offset: 0), changed: true),
                make(.scrollPage(offset: 60), changed: true),
                make(.scrollPage(offset: 120), changed: true),
            ]),
            ("tab_switch", [
                make(.terminal(tick: 10), changed: true),
                make(.lightDocs, changed: true),
                make(.terminal(tick: 10), changed: true),
            ]),
            ("slack_toast", [
                make(.slackToast(visible: false), changed: true),
                make(.slackToast(visible: true), changed: true),
                make(.slackToast(visible: true), changed: false),
            ]),
            ("idle", [
                make(.lightDocs, changed: true),
                make(.lightDocs, changed: false),
                make(.lightDocs, changed: false),
                make(.lightDocs, changed: false),
            ]),
        ]
    }

    private static func makeSyntheticDesktopBGRA(width w: Int, height h: Int, variant: DesktopVariant) -> ([UInt8], Int) {
        let stride = ((w * 4) + 63) & ~63
        var bgra = [UInt8](repeating: 0, count: stride * h)

        func fillRect(_ x0: Int, _ y0: Int, _ rw: Int, _ rh: Int, r: UInt8, g: UInt8, b: UInt8) {
            let cx0 = max(0, x0), cy0 = max(0, y0)
            let cx1 = min(w, x0 + rw), cy1 = min(h, y0 + rh)
            guard cx0 < cx1 && cy0 < cy1 else { return }
            bgra.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                for y in cy0..<cy1 {
                    let row = base.advanced(by: y * stride)
                    for x in cx0..<cx1 {
                        let o = x * 4
                        row[o] = b; row[o + 1] = g; row[o + 2] = r; row[o + 3] = 255
                    }
                }
            }
        }

        // Crisp synthetic glyph-like bars (high-frequency horizontal edges like real 12pt monospace text).
        func drawTextLine(x: Int, y: Int, chars: Int, seed: UInt32, r: UInt8, g: UInt8, b: UInt8) {
            var s = seed &+ 0x9E3779B9
            for i in 0..<chars {
                s = s &* 1664525 &+ 1013904223
                if (s & 7) == 0 { continue } // space
                let gx = x + i * 8
                let gw = 5 + Int((s >> 4) & 1)
                let gh = 9 + Int((s >> 6) & 3)
                fillRect(gx, y + (12 - gh), gw, gh, r: r, g: g, b: b)
                fillRect(gx + 1, y + (12 - gh) + 2, max(1, gw - 2), 2, r: 24, g: 26, b: 31)
            }
        }

        switch variant {
        case .terminal(let tick):
            fillRect(0, 0, w, h, r: 20, g: 22, b: 27)
            fillRect(0, 0, w, 36, r: 30, g: 33, b: 40) // title bar
            fillRect(16, 12, 12, 12, r: 255, g: 95, b: 86)
            fillRect(36, 12, 12, 12, r: 255, g: 189, b: 46)
            fillRect(56, 12, 12, 12, r: 39, g: 201, b: 63)
            for line in 0..<32 {
                let y = 58 + line * 22
                let isAccent = (line % 5 == 0)
                drawTextLine(x: 36, y: y, chars: 70 + (line * 7) % 45, seed: UInt32(line * 131 + 17),
                             r: isAccent ? 232 : 210, g: isAccent ? 164 : 216, b: isAccent ? 74 : 226)
            }
            // Active typing line at bottom-left
            drawTextLine(x: 36, y: 780, chars: 18 + tick * 6, seed: UInt32(9900 + tick), r: 120, g: 230, b: 170)
        case .terminalCursor(let on):
            let (base, _) = makeSyntheticDesktopBGRA(width: w, height: h, variant: .terminal(tick: 1))
            bgra = base
            if on {
                fillRect(240, 780, 7, 14, r: 235, g: 240, b: 248)
            }
        case .scrollPage(let offset):
            fillRect(0, 0, w, h, r: 16, g: 17, b: 21)
            fillRect(0, 0, 240, h, r: 23, g: 25, b: 31) // sidebar
            for i in 0..<12 {
                let cy = 40 + i * 130 - offset
                fillRect(280, cy, 860, 108, r: 29, g: 31, b: 39)
                fillRect(298, cy + 16, 120, 76, r: UInt8((60 + i * 25) & 0xFF), g: UInt8((90 + i * 19) & 0xFF), b: 190)
                drawTextLine(x: 438, y: cy + 22, chars: 62, seed: UInt32(i * 41), r: 235, g: 238, b: 245)
                drawTextLine(x: 438, y: cy + 48, chars: 76, seed: UInt32(i * 41 + 1), r: 160, g: 168, b: 182)
            }
        case .slackToast(let visible):
            let (base, _) = makeSyntheticDesktopBGRA(width: w, height: h, variant: .scrollPage(offset: 0))
            bgra = base
            if visible {
                fillRect(w - 340, 24, 316, 76, r: 42, g: 46, b: 58)
                fillRect(w - 324, 40, 44, 44, r: 232, g: 164, b: 74)
                drawTextLine(x: w - 266, y: 42, chars: 26, seed: 777, r: 245, g: 247, b: 252)
                drawTextLine(x: w - 266, y: 66, chars: 22, seed: 778, r: 170, g: 180, b: 195)
            }
        case .lightDocs:
            fillRect(0, 0, w, h, r: 248, g: 249, b: 251)
            fillRect(0, 0, w, 48, r: 236, g: 238, b: 243)
            fillRect(260, 80, 920, 760, r: 255, g: 255, b: 255)
            for line in 0..<26 {
                drawTextLine(x: 320, y: 120 + line * 24, chars: 88, seed: UInt32(3000 + line), r: 30, g: 34, b: 42)
            }
        }
        return (bgra, stride)
    }

    private static func loadPNGCorpus(dir: String) -> [(name: String, frames: [RawFrame])] {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: dir)
        guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return []
        }
        var out: [(String, [RawFrame])] = []
        for sub in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let isDir = (try? sub.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            let pngs = ((try? fm.contentsOfDirectory(at: sub, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension.lowercased() == "png" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            var frames: [RawFrame] = []
            for url in pngs {
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { continue }
                let w = img.width, h = img.height
                let stride = ((w * 4) + 63) & ~63
                var bgra = [UInt8](repeating: 0, count: stride * h)
                blitCGImage(img, into: &bgra, dstX: 0, dstY: 0, dstW: w, dstH: h, canvasW: w, canvasH: h, stride: stride)
                let changed: Bool
                if let prev = frames.last, prev.width == w, prev.height == h {
                    changed = framesDifferSignificantly(prev.bgra, bgra, width: w, height: h, strideA: prev.stride, strideB: stride)
                } else {
                    changed = true
                }
                frames.append(RawFrame(width: w, height: h, stride: stride, bgra: bgra, hasSignificantChange: changed))
            }
            if !frames.isEmpty { out.append((sub.lastPathComponent, frames)) }
        }
        return out
    }

    // MARK: - Image & Stats Helpers

    private static func makeCGImage(fromBGRA bgra: [UInt8], width: Int, height: Int, stride: Int) -> CGImage {
        let data = Data(bgra)
        let provider = CGDataProvider(data: data as CFData)!
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    private static func decodeJPEG(_ data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    private static func blitCGImage(_ img: CGImage, into canvas: inout [UInt8], dstX: Int, dstY: Int, dstW: Int, dstH: Int, canvasW: Int, canvasH: Int, stride: Int) {
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        canvas.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base, width: canvasW, height: canvasH, bitsPerComponent: 8,
                      bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo
                  ) else { return }
            let cgY = canvasH - dstY - dstH
            ctx.draw(img, in: CGRect(x: dstX, y: cgY, width: dstW, height: dstH))
        }
    }

    private static func downscaleBGRA(_ src: [UInt8], srcW: Int, srcH: Int, srcStride: Int, dstW: Int, dstH: Int, dstStride: Int) -> [UInt8] {
        let img = makeCGImage(fromBGRA: src, width: srcW, height: srcH, stride: srcStride)
        var out = [UInt8](repeating: 0, count: dstStride * dstH)
        blitCGImage(img, into: &out, dstX: 0, dstY: 0, dstW: dstW, dstH: dstH, canvasW: dstW, canvasH: dstH, stride: dstStride)
        return out
    }

    private static func decodedPSNR(referenceBGRA: [UInt8], width: Int, height: Int, stride: Int, jpeg: Data) -> Double {
        guard let img = decodeJPEG(jpeg) else { return 0 }
        let ds = width * 4
        var dec = [UInt8](repeating: 0, count: ds * height)
        blitCGImage(img, into: &dec, dstX: 0, dstY: 0, dstW: width, dstH: height, canvasW: width, canvasH: height, stride: ds)
        return computePSNR(a: referenceBGRA, b: dec, width: width, height: height, strideA: stride, strideB: ds)
    }

    private static func computePSNR(a: [UInt8], b: [UInt8], width: Int, height: Int, strideA: Int, strideB: Int) -> Double {
        var mseSum: Double = 0
        let count = Double(width * height * 3)
        guard count > 0 else { return 0 }
        for y in 0..<height {
            let ra = y * strideA
            let rb = y * strideB
            for x in 0..<width {
                let oa = ra + x * 4
                let ob = rb + x * 4
                let db = Double(Int(a[oa]) - Int(b[ob]))
                let dg = Double(Int(a[oa + 1]) - Int(b[ob + 1]))
                let dr = Double(Int(a[oa + 2]) - Int(b[ob + 2]))
                mseSum += db * db + dg * dg + dr * dr
            }
        }
        let mse = mseSum / count
        if mse <= 1e-9 { return 99.0 }
        return 10.0 * log10((255.0 * 255.0) / mse)
    }

    private static func framesDifferSignificantly(_ a: [UInt8], _ b: [UInt8], width: Int, height: Int, strideA: Int, strideB: Int) -> Bool {
        var diff = 0
        let total = width * height
        for y in Swift.stride(from: 0, to: height, by: 2) {
            let ra = y * strideA
            let rb = y * strideB
            for x in Swift.stride(from: 0, to: width, by: 2) {
                let oa = ra + x * 4
                let ob = rb + x * 4
                if abs(Int(a[oa + 1]) - Int(b[ob + 1])) > 16 { diff += 4 }
            }
        }
        return Double(diff) / Double(max(1, total)) > 0.001
    }

    private static func measureMedianMs(warmup: Int, iters: Int, _ body: () -> Void) -> Double {
        for _ in 0..<warmup { body() }
        var samples: [Double] = []
        samples.reserveCapacity(iters)
        for _ in 0..<iters {
            let t0 = CFAbsoluteTimeGetCurrent()
            body()
            samples.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        }
        samples.sort()
        return percentile(samples, 0.50)
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = max(0, min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded())))
        return sorted[idx]
    }

    private static func loadTileConfig(path: String?) -> TileDiffEncoder.Config? {
        guard let path, let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? JSONDecoder().decode(TileDiffEncoder.Config.self, from: data)
    }

    private static func stringFlag(_ args: [String], _ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    private static func intFlag(_ args: [String], _ name: String) -> Int? {
        stringFlag(args, name).flatMap(Int.init)
    }

    private static func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
    private static func round2(_ v: Double) -> Double { (v * 100).rounded() / 100 }
    private static func round3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }
    private static func round4(_ v: Double) -> Double { (v * 10000).rounded() / 10000 }

    private static func printJSON(_ obj: [String: Any], pretty: Bool) {
        var opts: JSONSerialization.WritingOptions = [.sortedKeys]
        if pretty { opts.insert(.prettyPrinted) }
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: opts),
           let s = String(data: data, encoding: .utf8) {
            print(s)
        }
    }
}
