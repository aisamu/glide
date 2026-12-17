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
    public var onFinalTranscript: ((String) -> Void)?
    public var onStateChange: ((Bool) -> Void)?
    public var onAudioLevel: ((Float) -> Void)?

    private let audioEngine = AVAudioEngine()
    private let collector = PCMCollector()
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var predecodeTimer: Timer?
    private var reuseContext: BatchWindowReuseContext?
    private var lastPredecodedCount = 0
    private var latestPartial = ""
    private var heardSpeech = false
    private var pushToTalkMode = false
    private var activeEngine = "fluidaudio"
    private var activeModel: FluidSTTModel = .ultra
    private var activeLanguage = Locale.current.identifier
    private var loopbackURL: String?
    public private(set) var isListening = false

    private static let trailingFillers: Set<String> = ["and", "or", "but", "um", "uh", "like", "to", "the", "a", "in", "on", "for"]
    private static let speechRMSThreshold: Float = 0.015

    public override init() {
        super.init()
    }

    public func start(config: GlideConfig, pushToTalk: Bool = false) throws {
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
        self.activeEngine = engine.lowercased()
        self.activeModel = model
        self.activeLanguage = localeIdentifier
        self.loopbackURL = loopbackURL
        self.pushToTalkMode = pushToTalk
        self.latestPartial = ""
        self.heardSpeech = false
        self.lastPredecodedCount = 0
        self.reuseContext = (activeEngine == "fluidaudio") ? BatchWindowReuseContext(maximumEntries: 8) : nil
        collector.clear()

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
        let usePCM = (activeEngine != "apple")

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
                        collectorRef.append(arr)
                    }
                }
            }

            let level = min(1.0, rms * 10.0)
            let isVoice = rms >= Self.speechRMSThreshold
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
        isListening = true
        onStateChange?(true)
    }

    public func stop(commit: Bool = true) {
        silenceTimer?.invalidate()
        silenceTimer = nil
        predecodeTimer?.invalidate()
        predecodeTimer = nil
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
        let didHearSpeech = heardSpeech || pushToTalkMode
        let reuse = reuseContext
        reuseContext = nil
        latestPartial = ""
        heardSpeech = false
        pushToTalkMode = false
        isListening = false
        onStateChange?(false)

        guard commit else { return }

        if activeEngine == "fluidaudio" && samples.count >= 1600 && didHearSpeech {
            let model = activeModel
            onPartialTranscript?(partialFallback.isEmpty ? "Transcribing on Neural Engine…" : partialFallback)
            Task {
                if let res = try? await FluidAudioSTT.shared.transcribe(samples16k: samples, model: model, reuse: reuse), !res.text.isEmpty {
                    await MainActor.run { self.onFinalTranscript?(res.text) }
                } else if !partialFallback.isEmpty {
                    await MainActor.run { self.onFinalTranscript?(partialFallback) }
                }
            }
            return
        }

        if activeEngine == "http", let url = loopbackURL, samples.count >= 1600 && didHearSpeech {
            let lang = activeLanguage
            Task {
                if let res = try? await LoopbackHTTPSTT.transcribe(samples16k: samples, baseURL: url, language: lang), !res.text.isEmpty {
                    await MainActor.run { self.onFinalTranscript?(res.text) }
                } else if !partialFallback.isEmpty {
                    await MainActor.run { self.onFinalTranscript?(partialFallback) }
                }
            }
            return
        }

        if !partialFallback.isEmpty {
            onFinalTranscript?(partialFallback)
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
        if isTrailing {
            delay = 1.75
        } else if isShortComplete {
            delay = 0.42
        } else {
            delay = 0.80
        }
        silenceTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.commitFinal() }
        }
    }

    private func commitFinal() {
        guard isListening else { return }
        stop(commit: true)
    }
}

/// Zero-download macOS TTS using AVSpeechSynthesizer (newest wins, instant barge-in stop).
@MainActor
public final class SpeechSpeaker {
    private let synth = AVSpeechSynthesizer()
    public init() {}

    public func speak(_ text: String, rate: Float = AVSpeechUtteranceDefaultSpeechRate) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if synth.isSpeaking {
            synth.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: clean)
        utterance.rate = rate
        synth.speak(utterance)
    }

    public func stop() {
        if synth.isSpeaking {
            synth.stopSpeaking(at: .immediate)
        }
    }
}
