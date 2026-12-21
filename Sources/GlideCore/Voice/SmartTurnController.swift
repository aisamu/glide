@preconcurrency import CoreML
import CryptoKit
import Foundation
import os

/// Optional on-device CoreML **Smart Turn v3.2** (BSD-2-Clause, `pipecat-ai/smart-turn-v3` via
/// `aufklarer/Smart-Turn-v3.2-CoreML`, ~16 MB) prosodic end-of-turn detector:
/// - Strictly opt-in / off by default; zero silent downloads and 0 bytes of audio buffer RAM when disabled.
/// - Takes the last 8 seconds (128,000 samples) of 16 kHz mono Float32 PCM (front zero-padded, most recent audio last).
/// - Verifies pinned HuggingFace commit + HTTPS host allowlist + per-file SHA-256 digests before install.
/// - Fails open (`nil`) whenever disabled, uncached, or loading, falling back seamlessly to Glide's silence timers.
/// Adapted from Benson's `SmartTurnController` (MIT).
public final class SmartTurnController: @unchecked Sendable {
    public static let shared = SmartTurnController()

    public static let sampleRate = 16_000
    public static let windowSamples = 128_000 // 8.0 seconds
    public static let defaultThreshold: Float = 0.5

    public static let pinnedRevision = "75f069717f500947195fa1945c46ddb472559cff"
    private static let hfRepoSlug = "aufklarer/Smart-Turn-v3.2-CoreML"
    public static var hfRepoBase: String {
        "https://huggingface.co/\(hfRepoSlug)/resolve/\(pinnedRevision)"
    }

    public static let modelRelativeFiles: [String] = [
        "smart_turn.mlmodelc/analytics/coremldata.bin",
        "smart_turn.mlmodelc/coremldata.bin",
        "smart_turn.mlmodelc/model.mil",
        "smart_turn.mlmodelc/weights/weight.bin",
    ]

    public static let expectedFileSHA256s: [String: String] = [
        "smart_turn.mlmodelc/analytics/coremldata.bin": "1646746d0029e78d26be065e62602d4f89e51013ec238b653adf7d7d21057f89",
        "smart_turn.mlmodelc/coremldata.bin": "9245ac99889c9d738cba6c89da9e851fd16488bf8effbc15a109d06b401c9383",
        "smart_turn.mlmodelc/model.mil": "41a6d9ac0f7d01d738e56ecdf4435e55f139591541b7cf1a4dba6b9ce2f1c9ef",
        "smart_turn.mlmodelc/weights/weight.bin": "b6295316741a0149e1fcab7cdf030e1b9bfb0eef778207accee91a2a9703a39c",
    ]

    public static let requireVerifiedSHA256 = true

    public static var modelFileURLs: [(relativePath: String, url: URL)] {
        modelRelativeFiles.compactMap { rel in
            URL(string: "\(hfRepoBase)/\(rel)").map { (rel, $0) }
        }
    }

    private struct RingState: Sendable {
        var enabled: Bool = false
        var isReady: Bool = false
        var isDownloading: Bool = false
        var ring: [Float] = []
        var writeIndex: Int = 0
        var validCount: Int = 0
    }

    private let ringState = OSAllocatedUnfairLock(initialState: RingState())
    private let worker = SmartTurnWorker()

    private init() {}

    public static func cachedModelDirectory() -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("Glide", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent("SmartTurn-v3.2", isDirectory: true)
            .appendingPathComponent("smart_turn.mlmodelc", isDirectory: true)
    }

    public static func isModelCachedOnDisk() -> Bool {
        guard let dir = cachedModelDirectory() else { return false }
        let fm = FileManager.default
        return fm.fileExists(atPath: dir.appendingPathComponent("coremldata.bin").path)
            && fm.fileExists(atPath: dir.appendingPathComponent("weights/weight.bin").path)
    }

    public var isReadyForInference: Bool {
        ringState.withLock { $0.enabled && $0.isReady }
    }

    public func setEnabled(_ enabled: Bool) {
        ringState.withLock { s in
            s.enabled = enabled
            if enabled {
                if s.isReady && s.ring.isEmpty {
                    s.ring = [Float](repeating: 0, count: Self.windowSamples)
                    s.writeIndex = 0
                    s.validCount = 0
                }
            } else {
                s.isReady = false
                s.ring.removeAll(keepingCapacity: false)
                s.writeIndex = 0
                s.validCount = 0
            }
        }
        if enabled {
            warmLoadIfCached()
        } else {
            Task.detached(priority: .utility) { [weak self] in
                await self?.worker.unload()
            }
        }
    }

    private struct SendableFloatBuffer: @unchecked Sendable {
        let base: UnsafeBufferPointer<Float>
    }

    public func pushAudioFloat16k(_ samples: UnsafeBufferPointer<Float>) {
        guard !samples.isEmpty else { return }
        let box = SendableFloatBuffer(base: samples)
        ringState.withLock { s in
            guard s.enabled, s.isReady, s.ring.count == Self.windowSamples else { return }
            let buf = box.base
            let cap = Self.windowSamples
            let count = buf.count
            if count >= cap {
                let start = count - cap
                for i in 0..<cap { s.ring[i] = buf[start + i] }
                s.writeIndex = 0
                s.validCount = cap
                return
            }
            let first = min(count, cap - s.writeIndex)
            for i in 0..<first { s.ring[s.writeIndex + i] = buf[i] }
            let second = count - first
            if second > 0 {
                for i in 0..<second { s.ring[i] = buf[first + i] }
            }
            s.writeIndex = (s.writeIndex + count) % cap
            s.validCount = min(cap, s.validCount + count)
        }
    }

    public func pushAudioFloat16k(_ samples: [Float]) {
        samples.withUnsafeBufferPointer { pushAudioFloat16k($0) }
    }

    public func resetAudioBuffer() {
        ringState.withLock { s in
            s.writeIndex = 0
            s.validCount = 0
        }
    }

    public func snapshotRecentAudio() -> [Float] {
        ringState.withLock { s in
            guard s.enabled, s.isReady, s.validCount > 0, s.ring.count == Self.windowSamples else { return [] }
            let cap = Self.windowSamples
            let n = s.validCount
            var out = [Float](repeating: 0, count: n)
            let start = (s.writeIndex - n + cap) % cap
            let first = min(n, cap - start)
            for i in 0..<first { out[i] = s.ring[start + i] }
            let second = n - first
            if second > 0 {
                for i in 0..<second { out[first + i] = s.ring[i] }
            }
            return out
        }
    }

    public func warmLoadIfCached() {
        let shouldLoad = ringState.withLock { $0.enabled && !$0.isReady }
        guard shouldLoad, let modelURL = Self.cachedModelDirectory(), Self.isModelCachedOnDisk() else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let loaded = await self.worker.load(from: modelURL)
            let stillEnabled: Bool = self.ringState.withLock { s in
                if loaded && s.enabled {
                    s.isReady = true
                    if s.ring.count != Self.windowSamples {
                        s.ring = [Float](repeating: 0, count: Self.windowSamples)
                    }
                    s.writeIndex = 0
                    s.validCount = 0
                    return true
                }
                s.isReady = false
                return false
            }
            if loaded && !stillEnabled {
                await self.worker.unload()
            }
        }
    }

    /// Explicit user-triggered download (~16 MB) with pinned SHA-256 verification and atomic staging.
    public func downloadAndLoad() async throws {
        let shouldStart: Bool = ringState.withLock { s in
            guard !s.isDownloading else { return false }
            s.isDownloading = true
            return true
        }
        guard shouldStart else { return }
        defer { ringState.withLock { $0.isDownloading = false } }
        try await Self.downloadModelBundle()
        setEnabled(true)
    }

    public func removeCachedModel() {
        setEnabled(false)
        if let dir = Self.cachedModelDirectory()?.deletingLastPathComponent() {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    public func predictEndOfTurn(pcm16k: [Float]? = nil) async -> Float? {
        guard isReadyForInference else { return nil }
        let audio = pcm16k ?? snapshotRecentAudio()
        guard audio.count >= Self.sampleRate / 4 else { return nil }
        return await worker.predict(audio: audio)
    }

    public static func buildPaddedWindow(from audio: [Float], targetCount: Int = windowSamples) -> [Float] {
        guard targetCount > 0 else { return [] }
        var window = [Float](repeating: 0, count: targetCount)
        if audio.count >= targetCount {
            let start = audio.count - targetCount
            for i in 0..<targetCount { window[i] = audio[start + i] }
        } else if !audio.isEmpty {
            let offset = targetCount - audio.count
            for i in 0..<audio.count { window[offset + i] = audio[i] }
        }
        return window
    }

    public static func adjustedSilenceMs(baseMs: Double, probability: Float) -> Double {
        if probability >= 0.72 { return min(baseMs, 160.0) }
        if probability >= defaultThreshold { return min(baseMs, 260.0) }
        if probability < 0.30 { return min(2200.0, max(baseMs, 1100.0)) }
        return baseMs
    }

    /// Returns `true` only for HTTPS URLs hosted on HuggingFace or its official LFS CDN domains.
    public static func isTrustedDownloadURL(_ url: URL?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty,
              !host.hasSuffix("."),
              url.user == nil,
              url.password == nil else {
            return false
        }
        if let port = url.port, port != 443 { return false }
        let exactAllowed: Set<String> = [
            "huggingface.co",
            "cdn-lfs.huggingface.co",
            "cdn-lfs-us-1.huggingface.co",
            "cdn-lfs.hf.co",
            "hf.co",
        ]
        if exactAllowed.contains(host) { return true }
        return host.hasSuffix(".huggingface.co") || host.hasSuffix(".hf.co")
    }

    public static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data? = try autoreleasepool { try handle.read(upToCount: 65_536) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func verifyFileSHA256(
        at url: URL,
        relativePath: String,
        expectedDigests: [String: String] = expectedFileSHA256s,
        requirePinned: Bool = requireVerifiedSHA256
    ) throws -> Bool {
        let expected = (expectedDigests[relativePath] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if expected.isEmpty {
            if requirePinned {
                throw NSError(domain: "SmartTurn", code: 6, userInfo: [NSLocalizedDescriptionKey: "Missing pinned SHA-256 for \(relativePath)"])
            }
            return false
        }
        let actual = try sha256Hex(ofFileAt: url)
        guard actual == expected else {
            throw NSError(domain: "SmartTurn", code: 7, userInfo: [NSLocalizedDescriptionKey: "SHA-256 mismatch for \(relativePath)"])
        }
        return true
    }

    private final class HTTPSOnlyRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(SmartTurnController.isTrustedDownloadURL(request.url) ? request : nil)
        }
    }

    private static func downloadModelBundle() async throws {
        guard let destModelDir = cachedModelDirectory() else {
            throw NSError(domain: "SmartTurn", code: 1, userInfo: [NSLocalizedDescriptionKey: "No Application Support directory"])
        }
        let parentDir = destModelDir.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let stagingRoot = parentDir.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingRoot) }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 180
        let delegate = HTTPSOnlyRedirectDelegate()
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var totalBytes = 0
        for rel in modelRelativeFiles {
            guard let url = URL(string: "\(hfRepoBase)/\(rel)"), isTrustedDownloadURL(url) else {
                throw NSError(domain: "SmartTurn", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid or untrusted model URL"])
            }
            let (tempFile, resp) = try await session.download(from: url)
            defer { try? fm.removeItem(at: tempFile) }
            guard let http = resp as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  isTrustedDownloadURL(http.url ?? url) else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                throw NSError(domain: "SmartTurn", code: 3, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code) downloading \(rel)"])
            }
            let attrs = try fm.attributesOfItem(atPath: tempFile.path)
            let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
            guard size > 0 else {
                throw NSError(domain: "SmartTurn", code: 4, userInfo: [NSLocalizedDescriptionKey: "Empty file: \(rel)"])
            }
            totalBytes += size
            guard totalBytes <= 45 * 1024 * 1024 else {
                throw NSError(domain: "SmartTurn", code: 5, userInfo: [NSLocalizedDescriptionKey: "Unexpected bundle size"])
            }
            _ = try verifyFileSHA256(at: tempFile, relativePath: rel)
            let target = stagingRoot.appendingPathComponent(rel)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.moveItem(at: tempFile, to: target)
        }

        let stagedModelDir = stagingRoot.appendingPathComponent("smart_turn.mlmodelc", isDirectory: true)
        let testCfg = MLModelConfiguration()
        testCfg.computeUnits = .cpuOnly
        _ = try MLModel(contentsOf: stagedModelDir, configuration: testCfg)

        if fm.fileExists(atPath: destModelDir.path) { try fm.removeItem(at: destModelDir) }
        try fm.moveItem(at: stagedModelDir, to: destModelDir)
    }
}

private actor SmartTurnWorker {
    private var model: MLModel?
    private var inputArray: MLMultiArray?

    private static func makeZeroedInputArray() -> MLMultiArray? {
        guard let arr = try? MLMultiArray(
            shape: [1, NSNumber(value: SmartTurnController.windowSamples)],
            dataType: .float32
        ) else { return nil }
        let ptr = arr.dataPointer.assumingMemoryBound(to: Float.self)
        ptr.initialize(repeating: 0, count: SmartTurnController.windowSamples)
        return arr
    }

    func load(from url: URL) -> Bool {
        if model != nil { return true }
        for units in [MLComputeUnits.cpuAndNeuralEngine, .cpuOnly] {
            let cfg = MLModelConfiguration()
            cfg.computeUnits = units
            if let loaded = try? MLModel(contentsOf: url, configuration: cfg) {
                self.model = loaded
                self.inputArray = Self.makeZeroedInputArray()
                return self.inputArray != nil
            }
        }
        return false
    }

    func unload() {
        model = nil
        inputArray = nil
    }

    func predict(audio: [Float]) -> Float? {
        guard let model, let inputArray else { return nil }
        let cap = SmartTurnController.windowSamples
        let ptr = inputArray.dataPointer.assumingMemoryBound(to: Float.self)
        let n = audio.count
        if n >= cap {
            let start = n - cap
            audio.withUnsafeBufferPointer { src in
                guard let base = src.baseAddress else { return }
                ptr.update(from: base.advanced(by: start), count: cap)
            }
        } else {
            let pad = cap - n
            ptr.initialize(repeating: 0, count: pad)
            if n > 0 {
                audio.withUnsafeBufferPointer { src in
                    guard let base = src.baseAddress else { return }
                    ptr.advanced(by: pad).update(from: base, count: n)
                }
            }
        }

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: ["audio": inputArray]),
              let out = try? model.prediction(from: provider),
              let probArr = out.featureValue(for: "probability")?.multiArrayValue,
              probArr.count >= 1 else {
            return nil
        }
        let value = probArr[0].floatValue
        guard value.isFinite else { return nil }
        return min(1.0, max(0.0, value))
    }
}
