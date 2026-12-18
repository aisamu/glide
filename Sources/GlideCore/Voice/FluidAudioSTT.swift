import AppKit
import AVFoundation
import FluidAudio
import Foundation

public struct STTResult: Sendable {
    public var text: String
    public var engine: String
    public var model: String
    public var latencyMs: Double
}

/// Supported FluidAudio CoreML models running natively on the Apple Neural Engine (ANE).
/// Leaves the CPU & GPU free for local LLMs (Ollama/MLX), WebGPU, and ScreenCaptureKit.
public enum FluidSTTModel: String, Codable, Sendable, CaseIterable {
    /// Parakeet Ultra (0.6B, 25 European langs, ~595 MB, ~68-88 ms/clip, 95x RT on M1 Pro, 2.13% WER).
    case ultra
    /// Phonon-2 (English-only, fastest ANE encoder 18.6 ms/15s, ~321 MB, 159x RT, macOS 15+).
    case phonon2
    /// Phonon-2.5 (multilingual 25 langs, ~358 MB, ANE encoder, macOS 15+).
    case phonon25
    /// Parakeet Redux (25 langs, smallest download ~220 MB, macOS 15+).
    case redux
    /// Bark 3.0 Clean (English-only, drops fillers/false starts/repeats, macOS 15+).
    case bark3Clean = "bark3-clean"
    /// Parakeet TDT v3 (25 langs, ~445 MB).
    case v3
    /// Parakeet TDT v2 (English-only, highest recall).
    case v2
    /// Parakeet TDT Japanese (ja, 0.6B).
    case japanese = "ja"
    /// Parakeet TDT-CTC 110M (ultra-lightweight English).
    case tiny110m = "110m"

    public var asrVersion: AsrModelVersion {
        switch self {
        case .ultra: return .ultra
        case .phonon2: return .phonon2
        case .phonon25: return .phonon25
        case .redux: return .redux
        case .bark3Clean: return .bark3Clean
        case .v3: return .v3
        case .v2: return .v2
        case .japanese: return .tdtJa
        case .tiny110m: return .tdtCtc110m
        }
    }

    public var summary: String {
        switch self {
        case .ultra: return "Parakeet Ultra — 25 langs, best accuracy/speed (~68 ms, ANE)"
        case .phonon2: return "Phonon-2 — English, fastest ANE encoder (~18.6 ms, 321 MB, macOS 15+)"
        case .phonon25: return "Phonon-2.5 — 25 langs, compact ANE (358 MB, macOS 15+)"
        case .redux: return "Parakeet Redux — 25 langs, smallest download (~220 MB, macOS 15+)"
        case .bark3Clean: return "Bark 3.0 Clean — English, drops fillers & false starts (macOS 15+)"
        case .v3: return "Parakeet TDT v3 — 25 langs (445 MB)"
        case .v2: return "Parakeet TDT v2 — English-only, high recall"
        case .japanese: return "Parakeet TDT Japanese — 0.6B"
        case .tiny110m: return "Parakeet TDT-CTC 110M — ultra-lightweight"
        }
    }
}

/// Manages the persistent FluidAudio `AsrManager` on the Apple Neural Engine.
/// - Lazy-loaded on first speech (or via `glide stt-setup`).
/// - Automatically unloads after 3 idle minutes to keep background RAM ~30 MB.
/// - Applies v0.18.7 decode-time custom vocabulary boosting Glide/Raycast + running app names!
public actor FluidAudioSTT {
    public static let shared = FluidAudioSTT()

    private var manager: AsrManager?
    private var loadedModel: FluidSTTModel?
    private var isLoading = false
    private var lastUsed: Date = .distantPast
    private var unloadTask: Task<Void, Never>?
    private let idleUnloadSeconds: TimeInterval = 180

    public init() {}

    public func isReady(for model: FluidSTTModel) -> Bool {
        manager != nil && loadedModel == model
    }

    /// Downloads (if not cached) and loads the selected CoreML model onto the Apple Neural Engine.
    public func ensureLoaded(model: FluidSTTModel = .ultra, extraVocab: [String] = []) async throws {
        if let mgr = manager, loadedModel == model {
            touch()
            if !extraVocab.isEmpty {
                await applyVocabulary(manager: mgr, extra: extraVocab)
            }
            return
        }
        guard !isLoading else {
            // Wait briefly if another caller is already warming the model.
            for _ in 0..<120 {
                try? await Task.sleep(for: .milliseconds(250))
                if manager != nil && loadedModel == model { return }
                if !isLoading { break }
            }
            return
        }
        isLoading = true
        defer { isLoading = false }

        if let old = manager {
            await old.cleanup()
            manager = nil
        }

        let models = try await AsrModels.downloadAndLoad(version: model.asrVersion)
        let mgr = AsrManager(config: .default)
        try await mgr.loadModels(models)
        await applyVocabulary(manager: mgr, extra: extraVocab)

        self.manager = mgr
        self.loadedModel = model
        touch()
    }

    /// Minimum RMS amplitude to run ASR; prevents Parakeet from hallucinating phrases on pure silence.
    public static let silenceRMSThreshold: Float = 0.002

    public static func rms(of samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples where s.isFinite { sum += s * s }
        return sqrt(sum / Float(samples.count))
    }

    private static func fileIsSilent(_ url: URL) -> Bool {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0 else { return false }
        let frames = AVAudioFrameCount(min(file.length, 16_000 * 30))
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: file.fileFormat.sampleRate, channels: 1, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let ch = buf.floatChannelData?[0] else { return false }
        do {
            try file.read(into: buf, frameCount: frames)
        } catch {
            return false
        }
        let n = Int(buf.frameLength)
        guard n > 0 else { return true }
        var sum: Float = 0
        for i in 0..<n {
            let s = ch[i]
            if s.isFinite { sum += s * s }
        }
        return sqrt(sum / Float(n)) < silenceRMSThreshold
    }

    /// Transcribes 16 kHz mono Float32 PCM samples on the Apple Neural Engine.
    /// Pass `reuse` (a `BatchWindowReuseContext`) for growing recordings so earlier windows are not re-decoded.
    public func transcribe(
        samples16k: [Float],
        model: FluidSTTModel = .ultra,
        extraVocab: [String] = [],
        reuse: BatchWindowReuseContext? = nil
    ) async throws -> STTResult {
        if samples16k.isEmpty || Self.rms(of: samples16k) < Self.silenceRMSThreshold {
            return STTResult(text: "", engine: "fluidaudio-ane", model: model.rawValue, latencyMs: 0)
        }
        try await ensureLoaded(model: model, extraVocab: extraVocab)
        guard let mgr = manager else {
            throw NSError(domain: "GlideSTT", code: 1, userInfo: [NSLocalizedDescriptionKey: "FluidAudio model not loaded."])
        }
        touch()
        let start = CFAbsoluteTimeGetCurrent()
        let layers = await mgr.decoderLayerCount
        var state = try TdtDecoderState(decoderLayers: layers)
        let result = try await mgr.transcribe(samples16k, decoderState: &state, reuse: reuse)
        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        return STTResult(
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
            engine: "fluidaudio-ane",
            model: model.rawValue,
            latencyMs: elapsed
        )
    }

    /// Transcribes an audio file URL (WAV/M4A/MP3/FLAC) directly via FluidAudio's resampler.
    public func transcribeFile(url: URL, model: FluidSTTModel = .ultra) async throws -> STTResult {
        if Self.fileIsSilent(url) {
            return STTResult(text: "", engine: "fluidaudio-ane", model: model.rawValue, latencyMs: 0)
        }
        try await ensureLoaded(model: model)
        guard let mgr = manager else {
            throw NSError(domain: "GlideSTT", code: 1, userInfo: [NSLocalizedDescriptionKey: "FluidAudio model not loaded."])
        }
        touch()
        let start = CFAbsoluteTimeGetCurrent()
        let layers = await mgr.decoderLayerCount
        var state = try TdtDecoderState(decoderLayers: layers)
        let result = try await mgr.transcribe(url, decoderState: &state)
        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        return STTResult(
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
            engine: "fluidaudio-ane",
            model: model.rawValue,
            latencyMs: elapsed
        )
    }

    public func unload() async {
        unloadTask?.cancel()
        unloadTask = nil
        if let mgr = manager {
            await mgr.cleanup()
        }
        manager = nil
        loadedModel = nil
    }

    private func touch() {
        lastUsed = Date()
        unloadTask?.cancel()
        let delay = idleUnloadSeconds
        unloadTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            await self?.unloadIfIdle()
        }
    }

    private func unloadIfIdle() async {
        if Date().timeIntervalSince(lastUsed) >= idleUnloadSeconds - 1 {
            await unload()
        }
    }

    /// Boosts Glide keywords, Raycast, and currently running macOS app names using v0.18.7 decode-time biasing.
    private func applyVocabulary(manager: AsrManager, extra: [String]) async {
        let allNames: [String] = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { $0.localizedName }
        let runningNames = Array(allNames.prefix(20))
        let builtins = ["Glide", "Raycast", "Ghostty", "Figma", "Linear", "Cursor", "Antigravity", "Confetti", "Allow once", "Undo", "Redo"]
        var seen = Set<String>()
        var terms: [CustomVocabularyTerm] = []
        for raw in (builtins + runningNames + extra) {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.count >= 3, seen.insert(clean.lowercased()).inserted else { continue }
            terms.append(CustomVocabularyTerm(text: clean))
        }
        if !terms.isEmpty {
            await manager.setCustomVocabulary(terms)
        }
    }
}

/// Optional strictly-loopback OpenAI-compatible HTTP STT client (for `mlx-qwen3-asr`, `whisper-server`, `parakeet-mlx`).
public enum LoopbackHTTPSTT {
    public static func transcribe(samples16k: [Float], baseURL: String, language: String? = nil) async throws -> STTResult {
        guard let parsed = URL(string: baseURL),
              let rawHost = parsed.host?.lowercased() else {
            throw NSError(domain: "GlideSTT", code: 2, userInfo: [NSLocalizedDescriptionKey: "Refused non-loopback local STT URL: \(baseURL)"])
        }
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard ["127.0.0.1", "localhost", "::1"].contains(host) else {
            throw NSError(domain: "GlideSTT", code: 2, userInfo: [NSLocalizedDescriptionKey: "Refused non-loopback local STT URL: \(baseURL)"])
        }
        let endpoint = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/audio/transcriptions"
        guard let url = URL(string: endpoint) else {
            throw NSError(domain: "GlideSTT", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid STT URL."])
        }

        let wav = encodeWAV16kMono(samples16k)
        let boundary = "GlideBoundary-\(UUID().uuidString)"
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(wav)
        body.append(Data("\r\n".utf8))
        if let language, !language.isEmpty {
            let iso = String(language.prefix(2)).lowercased()
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\n\(iso)\r\n".utf8))
        }
        body.append(Data("--\(boundary)--\r\n".utf8))

        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        let session = URLSession(configuration: cfg)
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        let start = CFAbsoluteTimeGetCurrent()
        let (data, resp) = try await session.data(for: req)
        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["text"] as? String else {
            throw NSError(domain: "GlideSTT", code: 4, userInfo: [NSLocalizedDescriptionKey: "Loopback STT server error."])
        }
        return STTResult(text: text.trimmingCharacters(in: .whitespacesAndNewlines), engine: "http-loopback", model: host, latencyMs: elapsed)
    }

    private static func encodeWAV16kMono(_ samples: [Float]) -> Data {
        let numSamples = samples.count
        let dataSize = UInt32(numSamples * 2)
        var out = Data(capacity: 44 + Int(dataSize))
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            out.append(Data(bytes: &le, count: MemoryLayout<T>.size))
        }
        out.append(Data("RIFF".utf8))
        appendLE(UInt32(36) + dataSize)
        out.append(Data("WAVEfmt ".utf8))
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM
        appendLE(UInt16(1)) // mono
        appendLE(UInt32(16000))
        appendLE(UInt32(32000))
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        out.append(Data("data".utf8))
        appendLE(dataSize)
        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
            appendLE(Int16(clamped * 32767.0))
        }
        return out
    }
}
