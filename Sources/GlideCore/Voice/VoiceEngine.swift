import AVFoundation
import FluidAudio
import Foundation
import os
import Speech

/// Thread-safe accumulator collecting 16 kHz mono Float32 PCM samples from the realtime audio tap.
private final class PCMCollector: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [Float]())
    private let maxSamples = 16_000 * 30 // 30s cap per utterance

    func append(_ newSamples: [Float]) {
        lock.withLock { buf in
            if buf.count + newSamples.count <= maxSamples {
                buf.append(contentsOf: newSamples)
            }
        }
    }

    func snapshot() -> [Float] {
        lock.withLock { $0 }
    }

    func drain() -> [Float] {
        lock.withLock { buf in
            let copy = buf
            buf.removeAll(keepingCapacity: true)
            return copy
        }
    }

    func clear() {
        lock.withLock { $0.removeAll(keepingCapacity: true) }
    }
}

/// Thread-safe holder forwarding AVAudioPCMBuffer to optional live Apple Speech partial recognizer.
private final class SpeechRequestBox: @unchecked Sendable {
    let request: SFSpeechAudioBufferRecognitionRequest?
    init(_ request: SFSpeechAudioBufferRecognitionRequest?) { self.request = request }
}

/// Hybrid two-pass voice engine:
/// - **Hardware AEC**: `AVAudioEngine` with `setVoiceProcessingEnabled(true)` (VoiceProcessingIO) so duplex barge-in works on MacBook speakers.
/// - **Pass 1 (live partials)**: Apple on-device `SFSpeechRecognizer` streams live words while speaking (if authorized) + smart trailing-pause VAD.
/// - **Pass 2 (final transcript, ~68-88 ms on ANE)**: `FluidAudio` Parakeet Ultra (or Phonon-2 / Redux / v2 / v3 / Bark3Clean / Japanese / 110M)
///   with decode-time custom vocabulary boosting Glide, Raycast, and running app names.
/// - Falls back seamlessly to Apple Speech (while model downloads or if `sttEngine == "apple"`) or loopback HTTP STT (`mlx-qwen3-asr` / `whisper-server`).
@MainActor
public final class VoiceEngine: NSObject {
    public var onPartialTranscript: ((String) -> Void)?
    public var onEarlyTranscript: ((String) -> Void)?
    public var onFinalTranscript: ((String) -> Void)?
    public var onSpeakerRejected: ((Float) -> Void)?
    public var onStateChange: ((Bool) -> Void)?
    public var onAudioLevel: ((Float) -> Void)?
    /// Called when a committed utterance produced no transcript, with the reason to show.
    public var onNothingHeard: ((String) -> Void)?
    private static let log = Logger(subsystem: "dev.glide.Glide", category: "voice")

    private let audioEngine = AVAudioEngine()
    private let collector = PCMCollector()
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var predecodeTimer: Timer?
    private var earlyStartTimer: Timer?
    private var reuseContext: BatchWindowReuseContext?
    private var lastPredecodedCount = 0
    private var latestPartial = ""
    private var heardSpeech = false
    private var earlyStartFired = false
    private var pushToTalkMode = false
    private var activeVoiceMode: VoiceMode = .agent
    private var earlyStartEnabled = true
    private var activeEngine = "fluidaudio"
    private var activeModel: FluidSTTModel = .ultra
    private var activeLanguage = Locale.current.identifier
    private var loopbackURL: String?
    private var useSileroVAD = false
    private var useNeuralAEC = false
    private var useSmartTurn = false
    private var useVoiceID = false
    private var smartTurnTask: Task<Void, Never>?
    public private(set) var isListening = false

    private static let trailingFillers: Set<String> = ["and", "or", "but", "um", "uh", "like", "to", "the", "a", "in", "on", "for"]
    private static let speechRMSThreshold: Float = 0.015

    public override init() {
        super.init()
    }

    public func start(config: GlideConfig, pushToTalk: Bool = false) throws {
        self.activeVoiceMode = config.voiceMode
        self.earlyStartEnabled = config.earlyStart
        self.useSileroVAD = config.useSileroVAD
        self.useNeuralAEC = config.useNeuralAEC
        self.useSmartTurn = config.useSmartTurn
        self.useVoiceID = config.useVoiceID
        SileroVADController.shared.setEnabled(config.useSileroVAD)
        SpeechEnhancerController.shared.setEnabled(config.useNeuralAEC)
        SmartTurnController.shared.setEnabled(config.useSmartTurn)
        SpeakerVerifierController.shared.setEnabled(config.useVoiceID)
        try start(
            engine: config.sttEngine,
            model: FluidSTTModel(rawValue: config.sttModel) ?? .ultra,
            localeIdentifier: config.voiceLanguage,
            loopbackURL: config.whisperLocalURL,
            pushToTalk: pushToTalk
        )
    }

    public func start(
        engine: String = "fluidaudio",
        model: FluidSTTModel = .ultra,
        localeIdentifier: String = Locale.current.identifier,
        loopbackURL: String? = nil,
        pushToTalk: Bool = false
    ) throws {
        guard !isListening else { return }
        let startedAt = CFAbsoluteTimeGetCurrent()
        Self.log.info("start engine=\(engine, privacy: .public) model=\(model.rawValue, privacy: .public) ptt=\(pushToTalk, privacy: .public)")
        self.activeEngine = engine.lowercased()
        self.activeModel = model
        self.activeLanguage = localeIdentifier
        self.loopbackURL = loopbackURL
        self.pushToTalkMode = pushToTalk
        self.latestPartial = ""
        self.heardSpeech = false
        self.earlyStartFired = false
        self.lastPredecodedCount = 0
        self.reuseContext = (activeEngine == "fluidaudio") ? BatchWindowReuseContext(maximumEntries: 8) : nil
        collector.clear()
        if useSileroVAD { SileroVADController.shared.resetStreamState() }
        if useSmartTurn { SmartTurnController.shared.resetAudioBuffer() }

        // Speculatively warm the frontmost AX tree while the user is still speaking (~0 ms perception on commit).
        AXLiveCache.shared.warmFrontmost()

        // Pre-warm FluidAudio model asynchronously in the background if using it.
        if activeEngine == "fluidaudio" {
            Task.detached(priority: .userInitiated) {
                try? await FluidAudioSTT.shared.ensureLoaded(model: model)
            }
            // Speculatively pre-decode earlier windows every 0.9s on longer utterances using BatchWindowReuseContext.
            predecodeTimer = Timer.scheduledTimer(withTimeInterval: 0.9, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.runSpeculativePredecode() }
            }
        }

        let inputNode = audioEngine.inputNode
        try? inputNode.setVoiceProcessingEnabled(true)

        // Optional live partial streaming via Apple Speech (zero download) when authorized.
        var req: SFSpeechAudioBufferRecognitionRequest? = nil
        if SFSpeechRecognizer.authorizationStatus() == .authorized || activeEngine == "apple" {
            let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)) ?? SFSpeechRecognizer()
            if let recognizer, recognizer.isAvailable {
                speechRecognizer = recognizer
                let r = SFSpeechAudioBufferRecognitionRequest()
                r.shouldReportPartialResults = true
                r.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
                r.addsPunctuation = true
                recognitionRequest = r
                req = r
                recognitionTask = recognizer.recognitionTask(with: r) { [weak self] result, _ in
                    Task { @MainActor in
                        guard let self, self.isListening, let result else { return }
                        let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty {
                            self.latestPartial = text
                            self.heardSpeech = true
                            self.onPartialTranscript?(text)
                            self.scheduleEndOfSpeech(for: text)
                            self.scheduleEarlyStart(for: text)
                        }
                    }
                }
            }
        }

        let inputFormat = inputNode.outputFormat(forBus: 0)
        let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let converter = AVAudioConverter(from: inputFormat, to: targetFormat)
        let collectorRef = collector
        let reqBox = SpeechRequestBox(req)
        let usePCM = (activeEngine != "apple") || useSileroVAD || useSmartTurn || useVoiceID || useNeuralAEC
        let sileroEnabled = useSileroVAD
        let aecEnabled = useNeuralAEC
        let smartTurnEnabled = useSmartTurn

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            reqBox.request?.append(buffer)

            var rms: Float = 0
            if let ch = buffer.floatChannelData?[0] {
                let n = Int(buffer.frameLength)
                var sum: Float = 0
                for i in 0..<n { sum += ch[i] * ch[i] }
                rms = sqrt(sum / max(1, Float(n)))
            }

            if usePCM, let converter {
                let ratio = 16_000.0 / max(1.0, inputFormat.sampleRate)
                let outFrames = AVAudioFrameCount(max(1, Int((Double(buffer.frameLength) * ratio).rounded(.up)) + 16))
                if let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) {
                    var error: NSError?
                    final class InputState: @unchecked Sendable { var provided = false }
                    let state = InputState()
                    converter.convert(to: outBuf, error: &error) { _, outStatus in
                        if state.provided {
                            outStatus.pointee = .noDataNow
                            return nil
                        }
                        state.provided = true
                        outStatus.pointee = .haveData
                        return buffer
                    }
                    if let outCh = outBuf.floatChannelData?[0], outBuf.frameLength > 0 {
                        let count = Int(outBuf.frameLength)
                        let arr = Array(UnsafeBufferPointer(start: outCh, count: count))
                        let sink: @Sendable ([Float]) -> Void = { processed in
                            collectorRef.append(processed)
                            if sileroEnabled {
                                SileroVADController.shared.pushAudioFloat16k(processed)
                            }
                            if smartTurnEnabled {
                                SmartTurnController.shared.pushAudioFloat16k(processed)
                            }
                        }
                        if aecEnabled {
                            SpeechEnhancerController.shared.enqueueAndEnhance(arr, onOutput: sink)
                        } else {
                            sink(arr)
                        }
                    }
                }
            }

            let level = min(1.0, rms * 10.0)
            let sileroSnap = sileroEnabled ? SileroVADController.shared.latestSnapshot : nil
            let isVoice: Bool = if let snap = sileroSnap, snap.isReady {
                snap.isVoiceActive
            } else {
                rms >= Self.speechRMSThreshold
            }
            Task { @MainActor in
                guard let self, self.isListening else { return }
                self.onAudioLevel?(level)
                if isVoice {
                    self.heardSpeech = true
                    self.scheduleEndOfSpeech(for: self.latestPartial)
                }
            }
        }

        audioEngine.prepare()
        try audioEngine.start()
        Self.log.info("audio running after \(Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000), privacy: .public) ms, input \(inputFormat.sampleRate, privacy: .public) Hz x\(inputFormat.channelCount, privacy: .public)")
        isListening = true
        onStateChange?(true)
    }

    public func stop(commit: Bool = true) {
        silenceTimer?.invalidate()
        silenceTimer = nil
        predecodeTimer?.invalidate()
        predecodeTimer = nil
        earlyStartTimer?.invalidate()
        earlyStartTimer = nil
        smartTurnTask?.cancel()
        smartTurnTask = nil
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil

        let samples = collector.drain()
        let partialFallback = latestPartial.trimmingCharacters(in: .whitespacesAndNewlines)
        let wasPTT = pushToTalkMode
        let didHearSpeech = heardSpeech || wasPTT
        let reuse = reuseContext
        reuseContext = nil
        latestPartial = ""
        heardSpeech = false
        pushToTalkMode = false
        isListening = false
        onStateChange?(false)

        let seconds = Double(samples.count) / 16_000.0
        let level = FluidAudioSTT.rms(of: samples)
        Self.log.info("stop commit=\(commit, privacy: .public) audio=\(seconds, format: .fixed(precision: 2), privacy: .public)s rms=\(level, format: .fixed(precision: 4), privacy: .public) heard=\(didHearSpeech, privacy: .public) partial=\(partialFallback.count, privacy: .public) chars")
        guard commit else { return }
        let nothingHeard: @MainActor (String) -> Void = { [weak self] reason in
            Self.log.notice("no transcript: \(reason, privacy: .public)")
            self?.onNothingHeard?(reason)
        }

        let voiceIDEnabled = useVoiceID
        let deliverFinal: @MainActor (String) -> Void = { [weak self] text in
            guard let self, !text.isEmpty else { return }
            Self.log.info("final \(text.count, privacy: .public) chars: \(text, privacy: .public)")
            guard voiceIDEnabled, samples.count >= 8_000 else {
                self.onFinalTranscript?(text)
                return
            }
            let durationSec = Double(samples.count) / 16_000.0
            let low = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isStopOrScroll = low == "stop" || low == "cancel" || low == "abort"
                || low.hasPrefix("scroll ") || low == "again"
            let deviceID = SpeakerVerifierController.currentDefaultInputDeviceUID()
            if wasPTT {
                Task { @MainActor in
                    await SpeakerVerifierController.shared.adaptFromVerifiedUtterance(float16k: samples, deviceID: deviceID)
                }
                self.onFinalTranscript?(text)
                return
            }
            guard SpeakerVerifierController.shouldEnforce(
                speechDurationSeconds: durationSec,
                isPTT: false,
                isManual: false,
                isStopOrScroll: isStopOrScroll
            ) else {
                self.onFinalTranscript?(text)
                return
            }
            Task { @MainActor in
                let verdict = await SpeakerVerifierController.shared.verify(float16k: samples, deviceID: deviceID)
                if verdict.accepted {
                    self.onFinalTranscript?(text)
                } else if let score = verdict.score {
                    self.onSpeakerRejected?(score)
                }
            }
        }

        if activeEngine == "fluidaudio" && samples.count >= 1600 && didHearSpeech {
            let model = activeModel
            onPartialTranscript?(partialFallback.isEmpty ? "Transcribing on Neural Engine…" : partialFallback)
            Task {
                var failure = "no words recognised in \(String(format: "%.1f", seconds)) s of audio (level \(String(format: "%.4f", level)))"
                do {
                    let res = try await FluidAudioSTT.shared.transcribe(samples16k: samples, model: model, reuse: reuse)
                    if !res.text.isEmpty {
                        await MainActor.run { deliverFinal(res.text) }
                        return
                    }
                } catch {
                    failure = "transcription failed: \(error.localizedDescription)"
                }
                if !partialFallback.isEmpty {
                    await MainActor.run { deliverFinal(partialFallback) }
                } else {
                    await MainActor.run { nothingHeard(failure) }
                }
            }
            return
        }

        if activeEngine == "http", let url = loopbackURL, samples.count >= 1600 && didHearSpeech {
            let lang = activeLanguage
            Task {
                if let res = try? await LoopbackHTTPSTT.transcribe(samples16k: samples, baseURL: url, language: lang), !res.text.isEmpty {
                    await MainActor.run { deliverFinal(res.text) }
                } else if !partialFallback.isEmpty {
                    await MainActor.run { deliverFinal(partialFallback) }
                }
            }
            return
        }

        if !partialFallback.isEmpty {
            deliverFinal(partialFallback)
        } else {
            nothingHeard(samples.count < 1600
                ? "only \(String(format: "%.2f", seconds)) s of audio captured"
                : "no speech detected in \(String(format: "%.1f", seconds)) s of audio")
        }
    }

    private func runSpeculativePredecode() {
        guard isListening, heardSpeech, activeEngine == "fluidaudio", let reuse = reuseContext else { return }
        let snap = collector.snapshot()
        guard snap.count >= 16_000 * 1, snap.count - lastPredecodedCount >= 8_000 else { return }
        lastPredecodedCount = snap.count
        let model = activeModel
        Task.detached(priority: .utility) {
            guard await FluidAudioSTT.shared.isReady(for: model) else { return }
            _ = try? await FluidAudioSTT.shared.transcribe(samples16k: snap, model: model, reuse: reuse)
        }
    }

    private func scheduleEndOfSpeech(for text: String) {
        guard !pushToTalkMode else { return }
        silenceTimer?.invalidate()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = trimmed.lowercased().split(separator: " ").map(String.init)
        let lastWord = words.last?.trimmingCharacters(in: .punctuationCharacters) ?? ""
        let isTrailing = Self.trailingFillers.contains(lastWord) || trimmed.hasSuffix(",")
        let hasTerminalPunct = trimmed.hasSuffix(".") || trimmed.hasSuffix("!") || trimmed.hasSuffix("?")
        let isShortComplete = hasTerminalPunct || (words.count >= 1 && words.count <= 3 && !isTrailing && !trimmed.isEmpty)
        let delay: TimeInterval
        if activeVoiceMode == .dictate {
            delay = isTrailing ? 1.75 : 0.70
        } else if isTrailing {
            delay = 1.75
        } else if isShortComplete {
            delay = 0.42
        } else {
            delay = 0.80
        }
        silenceTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.commitFinal() }
        }

        // Optional CoreML Smart Turn v3.2 prosodic refinement: shortens wait on clear completion,
        // extends wait gracefully when the user pauses mid-thought.
        if useSmartTurn && SmartTurnController.shared.isReadyForInference {
            smartTurnTask?.cancel()
            let baseMs = delay * 1000.0
            smartTurnTask = Task { @MainActor [weak self] in
                guard let prob = await SmartTurnController.shared.predictEndOfTurn(),
                      !Task.isCancelled,
                      let self, self.isListening else { return }
                let adjustedSec = SmartTurnController.adjustedSilenceMs(baseMs: baseMs, probability: prob) / 1000.0
                guard abs(adjustedSec - delay) >= 0.08 else { return }
                self.silenceTimer?.invalidate()
                self.silenceTimer = Timer.scheduledTimer(withTimeInterval: adjustedSec, repeats: false) { [weak self] _ in
                    Task { @MainActor in self?.commitFinal() }
                }
            }
        }
    }

    private func scheduleEarlyStart(for text: String) {
        earlyStartTimer?.invalidate()
        earlyStartTimer = nil
        guard activeVoiceMode == .agent, earlyStartEnabled, !pushToTalkMode, !earlyStartFired else { return }
        guard SpeechAddressFilter.looksCompleteForEarlyStart(text) else { return }
        earlyStartTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isListening, !self.earlyStartFired else { return }
                self.earlyStartFired = true
                self.onEarlyTranscript?(text)
            }
        }
    }

    private func commitFinal() {
        guard isListening else { return }
        stop(commit: true)
    }
}

/// Local TTS supporting optional loopback Kokoro (OpenAI-compatible `/v1/audio/speech`)
/// with automatic fallback to zero-download macOS `AVSpeechSynthesizer` (newest wins, instant barge-in stop).
@MainActor
public final class SpeechSpeaker {
    private let synth = AVSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?
    private var remoteTask: Task<Void, Never>?

    public init() {}

    /// Validates that a local TTS URL is strictly loopback (`127.0.0.1`, `localhost`, `::1`) and returns the speech endpoint.
    public static func resolvedLoopbackTTSURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var comps = URLComponents(string: trimmed) else { return nil }
        guard let scheme = comps.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        guard let rawHost = comps.host?.lowercased() else { return nil }
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard host == "127.0.0.1" || host == "localhost" || host == "::1" else { return nil }
        if !comps.path.hasSuffix("/audio/speech") {
            let base = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
            comps.path = base.isEmpty ? "/v1/audio/speech" : (base.hasSuffix("/v1") ? "\(base)/audio/speech" : "\(base)/v1/audio/speech")
        }
        return comps.url
    }

    public func speak(
        _ text: String,
        rate: Float = AVSpeechUtteranceDefaultSpeechRate,
        kokoroURL: String? = nil,
        voice: String? = nil,
        speed: Double = 1.0
    ) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        stop()

        if let rawURL = kokoroURL, let endpoint = Self.resolvedLoopbackTTSURL(rawURL) {
            let clampedSpeed = max(0.5, min(2.0, speed))
            let chosenVoice = (voice?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "af_heart"
            remoteTask = Task { [weak self] in
                if let audioData = await Self.fetchKokoroAudio(text: clean, endpoint: endpoint, voice: chosenVoice, speed: clampedSpeed),
                   !Task.isCancelled {
                    await MainActor.run {
                        guard let self else { return }
                        if let player = try? AVAudioPlayer(data: audioData) {
                            self.audioPlayer = player
                            player.prepareToPlay()
                            player.play()
                            return
                        }
                        self.speakSystem(clean, rate: rate)
                    }
                } else if !Task.isCancelled {
                    await MainActor.run {
                        self?.speakSystem(clean, rate: rate)
                    }
                }
            }
            return
        }

        speakSystem(clean, rate: rate)
    }

    public func stop() {
        remoteTask?.cancel()
        remoteTask = nil
        if let player = audioPlayer, player.isPlaying {
            player.stop()
        }
        audioPlayer = nil
        if synth.isSpeaking {
            synth.stopSpeaking(at: .immediate)
        }
    }

    private func speakSystem(_ clean: String, rate: Float) {
        let utterance = AVSpeechUtterance(string: clean)
        utterance.rate = rate
        synth.speak(utterance)
    }

    private static func fetchKokoroAudio(text: String, endpoint: URL, voice: String, speed: Double) async -> Data? {
        let payload: [String: Any] = [
            "model": "kokoro",
            "input": text,
            "voice": voice,
            "response_format": "wav",
            "speed": speed,
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        let session = URLSession(configuration: cfg)
        var req = URLRequest(url: endpoint, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              data.count > 44 else {
            return nil
        }
        return data
    }
}
