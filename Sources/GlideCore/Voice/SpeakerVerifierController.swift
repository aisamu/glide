import Accelerate
import CoreAudio
@preconcurrency import CoreML
import Darwin
import FluidAudio
import Foundation
import os

/// Optional, strictly opt-in (default OFF) on-device speaker verification powered by CoreML `wespeaker_v2`
/// (`FluidInference/speaker-diarization-coreml`, 256-dim L2-normalized embedding).
/// - Gated strictly to macOS 15.0+ (`isSupportedOnThisOS == false` on macOS 14) to avoid macOS 14 `libBNNS` CoreML crash.
/// - Persists ONLY a 256-float L2-normalized centroid per audio input device UID (`~1 KB` JSON written
///   atomically at mode `0600` to `~/Library/Application Support/Glide/voice_profiles.json`). Zero raw audio on disk.
/// - Always fails open `(true, nil)` when disabled, unsupported, not enrolled, or model unavailable.
/// Adapted from Benson's `SpeakerVerifierController` (MIT).
@MainActor
public final class SpeakerVerifierController {
    public static let shared = SpeakerVerifierController()

    public nonisolated static let sampleRate: Int = 16_000
    public nonisolated static let embeddingDim: Int = 256
    public nonisolated static let defaultWindowSamples: Int = 160_000
    public nonisolated static let defaultMaskFrames: Int = 589
    public nonisolated static let requiredEnrollmentPhrases: Int = 3
    public nonisolated static let minimumEnforceDurationSeconds: Double = 1.2
    public nonisolated static let defaultSimilarityThreshold: Float = 0.52
    private nonisolated static let minimumClipSamples: Int = 8_000
    private nonisolated static let minimumAdaptSamples: Int = 19_200

    public nonisolated static var isSupportedOnThisOS: Bool {
        if #available(macOS 15.0, *) { return true }
        return false
    }

    private struct LockState: Sendable {
        var enabled: Bool = false
        var isModelLoaded: Bool = false
        var hasAnyProfile: Bool = false
        var threshold: Float = SpeakerVerifierController.defaultSimilarityThreshold
    }

    private struct DeviceProfile: Codable, Sendable {
        var centroid: [Float]
        var sampleCount: Int
        var updatedAt: Date
    }

    private struct VoiceProfileStore: Codable, Sendable {
        var version: Int = 1
        var embeddingDim: Int = SpeakerVerifierController.embeddingDim
        var profiles: [String: DeviceProfile] = [:]
    }

    private nonisolated let stateLock = OSAllocatedUnfairLock(initialState: LockState())
    private nonisolated let profilesURL: URL
    private let worker = SpeakerEmbeddingWorker()

    private var store: VoiceProfileStore = VoiceProfileStore()
    private var pendingEnrollEmbeddings: [String: [[Float]]] = [:]
    private var activeDownloadTask: Task<Bool, Never>?
    private var warmLoadTask: Task<Void, Never>?

    public private(set) var isModelInstalled: Bool = false
    public private(set) var isDownloading: Bool = false
    public private(set) var statusNote: String = ""
    public var onStateChanged: (@MainActor () -> Void)?

    public nonisolated var isEnabled: Bool {
        get { stateLock.withLock { $0.enabled } }
        set {
            let changed = stateLock.withLock { s -> Bool in
                guard s.enabled != newValue else { return false }
                s.enabled = newValue
                return true
            }
            if changed {
                Task { @MainActor [weak self] in self?.applyEnabledTransition(newValue) }
            }
        }
    }

    public nonisolated var defaultThreshold: Float {
        get { stateLock.withLock { $0.threshold } }
        set {
            let clamped = newValue.isFinite ? min(0.99, max(-1.0, newValue)) : Self.defaultSimilarityThreshold
            stateLock.withLock { $0.threshold = clamped }
        }
    }

    public nonisolated var isEnrolled: Bool {
        stateLock.withLock { $0.hasAnyProfile }
    }

    public nonisolated var isReadyForVerification: Bool {
        stateLock.withLock { Self.isSupportedOnThisOS && $0.enabled && $0.hasAnyProfile && $0.isModelLoaded }
    }

    public var enrolledDeviceIDs: [String] { store.profiles.keys.sorted() }

    public func isEnrolled(deviceID: String) -> Bool {
        store.profiles[Self.normalizedDeviceID(deviceID)] != nil
    }

    public func pendingEnrollmentCount(deviceID: String = "default") -> Int {
        pendingEnrollEmbeddings[Self.normalizedDeviceID(deviceID)]?.count ?? 0
    }

    private convenience init() {
        self.init(profilesURL: Self.defaultProfilesFileURL())
    }

    public init(profilesURL: URL) {
        self.profilesURL = profilesURL
        self.isModelInstalled = Self.isModelCachedOnDisk()
        let loaded = Self.loadStoreFromDisk(at: profilesURL)
        self.store = loaded
        self.stateLock.withLock { $0.hasAnyProfile = !loaded.profiles.isEmpty }
    }

    public nonisolated static func defaultProfilesFileURL() -> URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Glide", isDirectory: true)
            .appendingPathComponent("voice_profiles.json", isDirectory: false)
    }

    public nonisolated static func modelRepositoryDirectory() -> URL {
        MLModelConfigurationUtils.defaultModelsDirectory(for: .diarizer)
    }

    public nonisolated static func cachedModelURL() -> URL {
        modelRepositoryDirectory().appendingPathComponent(ModelNames.Diarizer.embeddingFile, isDirectory: true)
    }

    public nonisolated static func isModelCachedOnDisk() -> Bool {
        let dir = cachedModelURL()
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("coremldata.bin").path) else {
            return false
        }
        guard let enumerator = FileManager.default.enumerator(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return true }
        for case let url as URL in enumerator {
            if url.pathExtension == "partial" { return false }
        }
        return true
    }

    public func setEnabled(_ enabled: Bool) {
        let effective = enabled && Self.isSupportedOnThisOS
        stateLock.withLock { $0.enabled = effective }
        if enabled && !Self.isSupportedOnThisOS {
            statusNote = "Speaker verification requires macOS 15 or later."
        }
        applyEnabledTransition(effective)
    }

    private func applyEnabledTransition(_ enabled: Bool) {
        warmLoadTask?.cancel()
        warmLoadTask = nil

        if enabled {
            isModelInstalled = Self.isModelCachedOnDisk()
            guard isModelInstalled, #available(macOS 15.0, *) else {
                onStateChanged?()
                return
            }
            let modelURL = Self.cachedModelURL()
            warmLoadTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let loaded = await self.worker.load(from: modelURL)
                guard !Task.isCancelled else { return }
                if loaded && self.isEnabled {
                    self.stateLock.withLock { $0.isModelLoaded = true }
                    self.statusNote = ""
                } else {
                    if loaded { await self.worker.unload() }
                    self.stateLock.withLock { $0.isModelLoaded = false }
                }
                self.onStateChanged?()
            }
        } else {
            stateLock.withLock { $0.isModelLoaded = false }
            let w = worker
            Task.detached(priority: .utility) { await w.unload() }
            onStateChanged?()
        }
    }

    @discardableResult
    public func downloadModelIfNeeded(progress: (@MainActor (String) -> Void)? = nil) async -> Bool {
        guard #available(macOS 15.0, *) else {
            let msg = "Speaker verification requires macOS 15 or later."
            statusNote = msg
            progress?(msg)
            onStateChanged?()
            return false
        }
        if let existing = activeDownloadTask { return await existing.value }

        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            self.isDownloading = true
            self.statusNote = "Preparing speaker model…"
            progress?(self.statusNote)
            self.onStateChanged?()

            defer {
                self.isDownloading = false
                self.activeDownloadTask = nil
                self.isModelInstalled = Self.isModelCachedOnDisk()
                self.onStateChanged?()
            }

            let repoDir = Self.modelRepositoryDirectory()
            let modelURL = Self.cachedModelURL()
            if Self.isModelCachedOnDisk() {
                if await self.worker.load(from: modelURL) {
                    self.stateLock.withLock { $0.isModelLoaded = self.isEnabled }
                    if !self.isEnabled { await self.worker.unload() }
                    self.statusNote = ""
                    progress?("Speaker model ready.")
                    return true
                }
                try? FileManager.default.removeItem(at: modelURL)
            }

            let resolvedURL = try? ModelRegistry.resolveModel(
                Repo.diarizer.remotePath,
                ModelNames.Diarizer.embeddingFile,
                revision: Repo.diarizer.revision
            )
            guard SmartTurnController.isTrustedDownloadURL(resolvedURL) else {
                let msg = "Blocked untrusted model registry URL."
                self.statusNote = msg
                progress?(msg)
                return false
            }

            let handler: ProgressHandler = { [weak self] snap in
                let label: String
                switch snap.phase {
                case .listing: label = "Checking speaker model files…"
                case .downloading(let c, let t):
                    let pct = Int(min(100.0, max(0.0, (snap.fractionCompleted * 100.0).rounded())))
                    label = t > 0 ? "Downloading speaker model (\(pct)%, \(c)/\(t))…" : "Downloading speaker model (\(pct)%)…"
                case .compiling(let name): label = "Compiling \(name)…"
                }
                Task { @MainActor in
                    self?.statusNote = label
                    progress?(label)
                }
            }

            do {
                try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
                try await Task.detached(priority: .userInitiated) {
                    try await ModelHub.download(
                        .diarizer,
                        subdirectory: ModelNames.Diarizer.embeddingFile,
                        to: repoDir,
                        progressHandler: handler
                    )
                }.value
            } catch {
                let msg = "Download failed: \(error.localizedDescription)"
                self.statusNote = msg
                progress?(msg)
                return false
            }

            let loaded = await self.worker.load(from: modelURL)
            guard loaded else {
                let msg = "Failed to load speaker model."
                self.statusNote = msg
                progress?(msg)
                self.stateLock.withLock { $0.isModelLoaded = false }
                return false
            }
            if self.isEnabled {
                self.stateLock.withLock { $0.isModelLoaded = true }
            } else {
                await self.worker.unload()
                self.stateLock.withLock { $0.isModelLoaded = false }
            }
            self.statusNote = ""
            progress?("Speaker model ready.")
            return true
        }

        activeDownloadTask = task
        return await task.value
    }

    public func enroll(samplesPCM16k: [[Int16]], deviceID: String = "default") async -> Bool {
        guard #available(macOS 15.0, *),
              samplesPCM16k.count >= Self.requiredEnrollmentPhrases,
              await ensureModelLoadedIfInstalled() else { return false }

        var embeddings: [[Float]] = []
        for clip in samplesPCM16k {
            guard clip.count >= Self.minimumClipSamples,
                  let emb = await worker.extractEmbedding(pcm16k: clip),
                  emb.count == Self.embeddingDim else { return false }
            embeddings.append(emb)
        }
        guard let centroid = Self.normalizedAverage(embeddings) else { return false }

        let key = Self.normalizedDeviceID(deviceID)
        store.profiles[key] = DeviceProfile(centroid: centroid, sampleCount: embeddings.count, updatedAt: Date())
        pendingEnrollEmbeddings.removeValue(forKey: key)
        guard persistStore() else { return false }
        let hasAny = !store.profiles.isEmpty
        stateLock.withLock { $0.hasAnyProfile = hasAny }
        onStateChanged?()
        return true
    }

    public func clearProfile(deviceID: String? = nil) {
        if let deviceID {
            let key = Self.normalizedDeviceID(deviceID)
            store.profiles.removeValue(forKey: key)
            pendingEnrollEmbeddings.removeValue(forKey: key)
        } else {
            store.profiles.removeAll()
            pendingEnrollEmbeddings.removeAll()
        }
        if store.profiles.isEmpty {
            try? FileManager.default.removeItem(at: profilesURL)
        } else {
            _ = persistStore()
        }
        let hasAny = !store.profiles.isEmpty
        stateLock.withLock { $0.hasAnyProfile = hasAny }
        onStateChanged?()
    }

    public func verify(pcm16k: [Int16], deviceID: String = "default") async -> (accepted: Bool, score: Float?) {
        guard #available(macOS 15.0, *), isEnabled, pcm16k.count >= Self.minimumClipSamples else {
            return (true, nil)
        }
        let key = Self.normalizedDeviceID(deviceID)
        guard let profile = store.profiles[key], profile.centroid.count == Self.embeddingDim else {
            return (true, nil)
        }
        guard await ensureModelLoadedIfInstalled(),
              let emb = await worker.extractEmbedding(pcm16k: pcm16k),
              emb.count == Self.embeddingDim else {
            return (true, nil)
        }
        let score = Self.cosineSimilarity(emb, profile.centroid)
        guard score.isFinite else { return (true, nil) }
        return (score >= defaultThreshold, score)
    }

    public func verify(float16k: [Float], deviceID: String = "default") async -> (accepted: Bool, score: Float?) {
        await verify(pcm16k: Self.floatToInt16(float16k), deviceID: deviceID)
    }

    public func adaptFromVerifiedUtterance(pcm16k: [Int16], deviceID: String = "default") async {
        guard #available(macOS 15.0, *), isEnabled, pcm16k.count >= Self.minimumAdaptSamples else { return }
        let key = Self.normalizedDeviceID(deviceID)
        guard var profile = store.profiles[key],
              profile.centroid.count == Self.embeddingDim,
              await ensureModelLoadedIfInstalled(),
              let emb = await worker.extractEmbedding(pcm16k: pcm16k),
              emb.count == Self.embeddingDim else { return }

        let blended = Self.emaBlend(current: profile.centroid, sample: emb, alpha: 0.05)
        guard blended.count == Self.embeddingDim, Self.hasNonZeroNorm(blended) else { return }
        profile.centroid = blended
        profile.sampleCount += 1
        profile.updatedAt = Date()
        store.profiles[key] = profile
        _ = persistStore()
    }

    public func adaptFromVerifiedUtterance(float16k: [Float], deviceID: String = "default") async {
        await adaptFromVerifiedUtterance(pcm16k: Self.floatToInt16(float16k), deviceID: deviceID)
    }

    @available(macOS 15.0, *)
    private func ensureModelLoadedIfInstalled() async -> Bool {
        if await worker.isLoaded() {
            stateLock.withLock { $0.isModelLoaded = true }
            return true
        }
        guard Self.isModelCachedOnDisk() else {
            isModelInstalled = false
            stateLock.withLock { $0.isModelLoaded = false }
            return false
        }
        isModelInstalled = true
        let loaded = await worker.load(from: Self.cachedModelURL())
        stateLock.withLock { $0.isModelLoaded = loaded }
        return loaded
    }

    // MARK: - Pure Sendable Helpers

    public nonisolated static func floatToInt16(_ samples: [Float]) -> [Int16] {
        var out = [Int16](repeating: 0, count: samples.count)
        for i in samples.indices {
            let clamped = max(-1.0, min(1.0, samples[i].isFinite ? samples[i] : 0))
            out[i] = Int16(clamped * 32_767.0)
        }
        return out
    }

    public nonisolated static func l2Normalize(_ v: [Float]) -> [Float] {
        guard !v.isEmpty else { return [] }
        var clean = v.map { $0.isFinite ? $0 : 0.0 }
        var sumSq: Float = 0
        clean.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            vDSP_svesq(ptr, 1, &sumSq, vDSP_Length(buf.count))
        }
        guard sumSq.isFinite && sumSq > 1e-12 else { return [Float](repeating: 0, count: clean.count) }
        var invNorm = 1.0 / sqrtf(sumSq)
        clean.withUnsafeMutableBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            vDSP_vsmul(ptr, 1, &invNorm, ptr, 1, vDSP_Length(buf.count))
        }
        return clean
    }

    public nonisolated static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard !a.isEmpty, a.count == b.count else { return 0 }
        var dot: Double = 0, normA: Double = 0, normB: Double = 0
        for i in 0..<a.count {
            let x = a[i].isFinite ? Double(a[i]) : 0.0
            let y = b[i].isFinite ? Double(b[i]) : 0.0
            dot += x * y
            normA += x * x
            normB += y * y
        }
        let denom = sqrt(normA * normB)
        guard denom.isFinite && denom > 1e-12 else { return 0 }
        return min(1.0, max(-1.0, Float(dot / denom)))
    }

    public nonisolated static func emaBlend(current: [Float], sample: [Float], alpha: Float = 0.05) -> [Float] {
        guard !current.isEmpty else { return l2Normalize(sample) }
        guard !sample.isEmpty, current.count == sample.count else { return l2Normalize(current) }
        let a = alpha.isFinite ? min(1.0, max(0.0, alpha)) : 0.05
        let oneMinusA = 1.0 - a
        let curNorm = l2Normalize(current)
        let smpNorm = l2Normalize(sample)
        var blended = [Float](repeating: 0, count: current.count)
        for i in 0..<current.count { blended[i] = oneMinusA * curNorm[i] + a * smpNorm[i] }
        return l2Normalize(blended)
    }

    public nonisolated static func shouldEnforce(
        speechDurationSeconds: Double,
        isPTT: Bool,
        isManual: Bool,
        isStopOrScroll: Bool
    ) -> Bool {
        speechDurationSeconds.isFinite
            && speechDurationSeconds >= minimumEnforceDurationSeconds
            && !isPTT
            && !isManual
            && !isStopOrScroll
    }

    public nonisolated static func currentDefaultInputDeviceUID() -> String {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID) == noErr,
              deviceID != AudioObjectID(kAudioObjectUnknown) else { return "default" }
        var uid: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &uidAddr, 0, nil, &uidSize, &uid) == noErr,
              let retained = uid?.takeRetainedValue() else { return "default" }
        let value = (retained as String).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? "default" : value
    }

    private nonisolated static func normalizedDeviceID(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "default" : trimmed
    }

    private nonisolated static func hasNonZeroNorm(_ v: [Float]) -> Bool {
        var sumSq: Float = 0
        v.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            vDSP_svesq(ptr, 1, &sumSq, vDSP_Length(buf.count))
        }
        return sumSq.isFinite && sumSq > 1e-12
    }

    private nonisolated static func normalizedAverage(_ vectors: [[Float]]) -> [Float]? {
        guard let first = vectors.first, first.count == embeddingDim else { return nil }
        var accum = [Double](repeating: 0, count: embeddingDim)
        var count = 0
        for vec in vectors where vec.count == embeddingDim {
            let unit = l2Normalize(vec)
            guard hasNonZeroNorm(unit) else { continue }
            for i in 0..<embeddingDim { accum[i] += Double(unit[i]) }
            count += 1
        }
        guard count > 0 else { return nil }
        let inv = 1.0 / Double(count)
        let normalized = l2Normalize(accum.map { Float($0 * inv) })
        return hasNonZeroNorm(normalized) ? normalized : nil
    }

    private nonisolated static func loadStoreFromDisk(at url: URL) -> VoiceProfileStore {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(VoiceProfileStore.self, from: data) else {
            return VoiceProfileStore()
        }
        var sanitized = VoiceProfileStore()
        for (key, profile) in decoded.profiles {
            guard profile.centroid.count == embeddingDim else { continue }
            let unit = l2Normalize(profile.centroid)
            guard hasNonZeroNorm(unit) else { continue }
            sanitized.profiles[normalizedDeviceID(key)] = DeviceProfile(
                centroid: unit,
                sampleCount: max(1, profile.sampleCount),
                updatedAt: profile.updatedAt
            )
        }
        return sanitized
    }

    private func persistStore() -> Bool {
        guard let data = try? JSONEncoder().encode(store) else { return false }
        return Self.writeAtomicallyMode0600(data, to: profilesURL)
    }

    private nonisolated static func writeAtomicallyMode0600(_ data: Data, to url: URL) -> Bool {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        let tempURL = dir.appendingPathComponent(".voice_profiles-\(UUID().uuidString).tmp")
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }

        var writeOK = true
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    writeOK = false
                    break
                }
                if n == 0 { writeOK = false; break }
                written += n
            }
        }
        let closeOK = (Darwin.close(fd) == 0)
        guard writeOK && closeOK else { _ = Darwin.unlink(tempURL.path); return false }
        guard Darwin.rename(tempURL.path, url.path) == 0 else { _ = Darwin.unlink(tempURL.path); return false }
        return true
    }
}

private actor SpeakerEmbeddingWorker {
    private var model: MLModel?
    private var waveformShape: [NSNumber] = [3, NSNumber(value: SpeakerVerifierController.defaultWindowSamples)]
    private var windowSamples: Int = SpeakerVerifierController.defaultWindowSamples
    private var hasMaskInput: Bool = true
    private var maskShape: [NSNumber] = [3, NSNumber(value: SpeakerVerifierController.defaultMaskFrames)]
    private var maskFrames: Int = SpeakerVerifierController.defaultMaskFrames
    private var outputName: String = "embedding"

    func isLoaded() -> Bool { model != nil }

    @available(macOS 15.0, *)
    func load(from url: URL) -> Bool {
        if model != nil { return true }
        for units in [MLComputeUnits.cpuAndNeuralEngine, .cpuOnly] {
            let cfg = MLModelConfiguration()
            cfg.computeUnits = units
            cfg.allowLowPrecisionAccumulationOnGPU = true
            if let loaded = try? MLModel(contentsOf: url, configuration: cfg) {
                configureShapes(from: loaded)
                self.model = loaded
                return true
            }
        }
        return false
    }

    func unload() { model = nil }

    private func configureShapes(from model: MLModel) {
        let desc = model.modelDescription
        if let wfConstraint = desc.inputDescriptionsByName["waveform"]?.multiArrayConstraint {
            let raw = resolvedShape(from: wfConstraint, fallback: [3, SpeakerVerifierController.defaultWindowSamples])
            waveformShape = raw.map { NSNumber(value: $0) }
            windowSamples = max(1, raw.last ?? SpeakerVerifierController.defaultWindowSamples)
        } else {
            waveformShape = [3, NSNumber(value: SpeakerVerifierController.defaultWindowSamples)]
            windowSamples = SpeakerVerifierController.defaultWindowSamples
        }
        if let mkConstraint = desc.inputDescriptionsByName["mask"]?.multiArrayConstraint {
            hasMaskInput = true
            let batch = waveformShape.count >= 2 ? max(1, waveformShape[0].intValue) : 3
            let raw = resolvedShape(from: mkConstraint, fallback: [batch, SpeakerVerifierController.defaultMaskFrames])
            maskShape = raw.map { NSNumber(value: $0) }
            maskFrames = max(1, raw.last ?? SpeakerVerifierController.defaultMaskFrames)
        } else {
            hasMaskInput = false
        }
        if desc.outputDescriptionsByName["embedding"] != nil {
            outputName = "embedding"
        } else if let first = desc.outputDescriptionsByName.keys.sorted().first {
            outputName = first
        } else {
            outputName = "embedding"
        }
    }

    private func resolvedShape(from constraint: MLMultiArrayConstraint, fallback: [Int]) -> [Int] {
        let staticDims = constraint.shape.map(\.intValue)
        if !staticDims.isEmpty && staticDims.allSatisfy({ $0 > 0 }) { return staticDims }
        let sc = constraint.shapeConstraint
        if let firstEnum = sc.enumeratedShapes.first {
            let dims = firstEnum.map(\.intValue)
            if !dims.isEmpty && dims.allSatisfy({ $0 > 0 }) { return dims }
        }
        if !sc.sizeRangeForDimension.isEmpty {
            return sc.sizeRangeForDimension.enumerated().map { idx, rangeVal in
                let r = rangeVal.rangeValue
                let target = idx < fallback.count ? fallback[idx] : max(1, r.location)
                if r.location > 0 && target < r.location { return r.location }
                if r.length > 0 {
                    let (upperExclusive, overflow) = r.location.addingReportingOverflow(r.length)
                    if !overflow && target > upperExclusive - 1 { return max(1, upperExclusive - 1) }
                }
                return max(1, target)
            }
        }
        return fallback
    }

    @available(macOS 15.0, *)
    func extractEmbedding(pcm16k: [Int16]) -> [Float]? {
        guard let model, !pcm16k.isEmpty else { return nil }
        let wfShape = self.waveformShape
        let winSamples = self.windowSamples
        let includeMask = self.hasMaskInput
        let mkShape = self.maskShape
        let mkFrames = self.maskFrames
        let outName = self.outputName

        return autoreleasepool {
            let slice: ArraySlice<Int16> = pcm16k.count > winSamples
                ? pcm16k[(pcm16k.count - winSamples)...]
                : pcm16k[...]
            let srcCount = slice.count
            guard srcCount > 0 else { return nil }

            guard let waveformArray = try? MLMultiArray(shape: wfShape, dataType: .float32) else { return nil }
            let wfPtr = waveformArray.dataPointer.assumingMemoryBound(to: Float.self)
            vDSP_vclr(wfPtr, 1, vDSP_Length(waveformArray.count))

            var scale: Float = 1.0 / 32_768.0
            slice.withUnsafeBufferPointer { srcBuf in
                guard let srcPtr = srcBuf.baseAddress else { return }
                let n = vDSP_Length(srcCount)
                vDSP_vflt16(srcPtr, 1, wfPtr, 1, n)
                vDSP_vsmul(wfPtr, 1, &scale, wfPtr, 1, n)
            }
            var filled = srcCount
            while filled < winSamples {
                let copyCount = min(filled, winSamples - filled)
                _ = memcpy(wfPtr.advanced(by: filled), wfPtr, copyCount * MemoryLayout<Float>.stride)
                filled += copyCount
            }

            var features: [String: Any] = ["waveform": waveformArray]
            if includeMask {
                guard let maskArray = try? MLMultiArray(shape: mkShape, dataType: .float32) else { return nil }
                let mkPtr = maskArray.dataPointer.assumingMemoryBound(to: Float.self)
                vDSP_vclr(mkPtr, 1, vDSP_Length(maskArray.count))
                var one: Float = 1.0
                vDSP_vfill(&one, mkPtr, 1, vDSP_Length(min(mkFrames, maskArray.count)))
                features["mask"] = maskArray
            }

            guard let provider = try? MLDictionaryFeatureProvider(dictionary: features),
                  let output = try? model.prediction(from: provider),
                  let embArray = output.featureValue(for: outName)?.multiArrayValue else { return nil }

            let dim = SpeakerVerifierController.embeddingDim
            let rank = embArray.shape.count
            guard (embArray.shape.last?.intValue ?? embArray.count) >= dim else { return nil }

            var vec = [Float](repeating: 0, count: dim)
            if rank <= 1 {
                for i in 0..<dim { vec[i] = embArray[i].floatValue }
            } else {
                var idx = [NSNumber](repeating: 0, count: rank)
                for i in 0..<dim {
                    idx[rank - 1] = NSNumber(value: i)
                    vec[i] = embArray[idx].floatValue
                }
            }
            guard vec.allSatisfy(\.isFinite) else { return nil }
            let normalized = SpeakerVerifierController.l2Normalize(vec)
            var sumSq: Float = 0
            normalized.withUnsafeBufferPointer { buf in
                guard let p = buf.baseAddress else { return }
                vDSP_svesq(p, 1, &sumSq, vDSP_Length(dim))
            }
            return (sumSq.isFinite && sumSq > 1e-6) ? normalized : nil
        }
    }
}
