import AppKit
import GlideCore
import SwiftUI

/// Manages transparent, notch-safe, screen-share-invisible (`sharingType = .none`) floating `NSPanel`s.
@MainActor
final class OverlayController: OverlaySink, DaemonUIHandler {
    let model = OverlayModel()
    var onAgentWorkingChanged: ((Bool) -> Void)?
    private var pillPanel: NSPanel?
    private var canvasPanel: NSPanel?
    private let engine: EscalationEngine
    private let voice = VoiceEngine()
    private let speaker = SpeechSpeaker()
    private let dictation = DictationSession()
    private var lastAgentSummary = ""
    private var earlyTranscriptNormalized: String?
    /// Whether ⌃Space is still held; voice capture takes seconds to start, so a release can arrive first.
    private var pttHeld = false

    init(engine: EscalationEngine) {
        self.engine = engine
        wireVoice()
    }

    func setupPanels() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let vis = screen.visibleFrame

        // Floating pill positioned safely below menu bar & notch at top-right.
        let pillRect = NSRect(x: vis.maxX - 404, y: vis.maxY - 190, width: 396, height: 180)
        let pill = NSPanel(
            contentRect: pillRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        pill.isOpaque = false
        pill.backgroundColor = .clear
        pill.hasShadow = false
        pill.level = .floating
        pill.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        pill.isMovableByWindowBackground = true
        // Invisible to screen sharing/recordings by default; set GLIDE_CAPTURE_OVERLAY=1 when recording demos.
        let hideFromCapture = ProcessInfo.processInfo.environment["GLIDE_CAPTURE_OVERLAY"] != "1"
        pill.sharingType = hideFromCapture ? .none : .readOnly

        let view = FloatingPillView(
            model: model,
            onSubmit: { [weak self] text in self?.submit(text) },
            onToggleVoice: { [weak self] in self?.toggleVoice() },
            onStop: { [weak self] in self?.stopAll() },
            onApprove: { [weak self] cmd in self?.approve(cmd) },
            onDeny: { [weak self] in
                self?.model.pendingCommand = nil
                self?.model.pendingReason = nil
                self?.model.replyText = "Cancelled."
            }
        )
        pill.contentView = NSHostingView(rootView: view)
        pillPanel = pill

        // Full-screen click-through overlay canvas for numbered hints & guide arrows/rings.
        let canvas = NSPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        canvas.isOpaque = false
        canvas.backgroundColor = .clear
        canvas.hasShadow = false
        canvas.ignoresMouseEvents = true
        canvas.level = .screenSaver
        canvas.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        canvas.sharingType = hideFromCapture ? .none : .readOnly
        canvas.contentView = NSHostingView(rootView: AnnotationsCanvasView(model: model, screenOrigin: screen.frame.origin))
        canvasPanel = canvas
    }

    func showPill(expanded: Bool = false) {
        if pillPanel == nil { setupPanels() }
        model.isExpanded = expanded
        pillPanel?.orderFrontRegardless()
        if expanded {
            pillPanel?.makeKey()
        }
    }

    func hidePill() {
        pillPanel?.orderOut(nil)
    }

    func startPTT() {
        pttHeld = true
        guard !voice.isListening else { return }
        speaker.stop()
        Task {
            await engine.cancel()
            let cfg = await engine.store.loadConfig()
            await MainActor.run {
                self.showPill(expanded: false)
                do {
                    try self.voice.start(config: cfg, pushToTalk: true)
                    if !self.pttHeld {
                        // Released while capture was starting: commit what was heard instead of recording on.
                        self.voice.stop(commit: true)
                    }
                } catch {
                    self.model.replyText = error.localizedDescription
                }
            }
        }
    }

    func stopPTT() {
        pttHeld = false
        guard voice.isListening else { return }
        voice.stop(commit: true)
    }

    func toggleVoice() {
        if voice.isListening {
            voice.stop(commit: true)
        } else {
            speaker.stop()
            Task {
                await engine.cancel()
                let cfg = await engine.store.loadConfig()
                await MainActor.run {
                    self.showPill(expanded: false)
                    do {
                        try self.voice.start(config: cfg)
                    } catch {
                        self.model.replyText = error.localizedDescription
                    }
                }
            }
        }
    }

    func stopAll() {
        voice.stop(commit: false)
        speaker.stop()
        LocalWatcherManager.shared.cancelAll()
        model.isWorking = false
        onAgentWorkingChanged?(false)
        model.pendingCommand = nil
        model.pendingReason = nil
        earlyTranscriptNormalized = nil
        model.numberedElements = []
        model.annotations = []
        canvasPanel?.orderOut(nil)
        Task { await engine.cancel() }
    }

    private func submit(_ text: String) {
        model.isWorking = true
        model.statusTitle = String(text.prefix(36))
        model.replyText = ""
        model.pendingCommand = nil
        model.pendingReason = nil

        Task {
            let res = await engine.run(request: text)
            let cfg = await engine.store.loadConfig()
            await MainActor.run {
                self.model.isWorking = false
                self.model.lastTierLabel = res.tier.label
                self.model.lastTokens = res.totalInputTokens + res.totalOutputTokens
                self.model.pendingCommand = res.pendingCommand
                self.model.pendingReason = res.pendingReason
                self.model.replyText = res.summary
                if res.pendingCommand == nil && !res.summary.isEmpty {
                    self.lastAgentSummary = res.summary
                }
                if cfg.speakReplies && res.pendingCommand == nil {
                    self.speaker.speak(
                        res.summary,
                        kokoroURL: cfg.kokoroLocalURL,
                        voice: cfg.ttsVoice,
                        speed: cfg.ttsRate
                    )
                }
            }
        }
    }

    private func approve(_ cmd: String) {
        model.pendingCommand = nil
        model.pendingReason = nil
        model.isWorking = true
        Task {
            let res = await engine.approveAndExecute(dslLine: cmd)
            await MainActor.run {
                self.model.isWorking = false
                self.model.replyText = res.message
            }
        }
    }

    private func wireVoice() {
        voice.onPartialTranscript = { [weak self] text in
            self?.model.transcript = text
        }
        voice.onEarlyTranscript = { [weak self] text in
            guard let self else { return }
            Task { @MainActor in
                let cfg = await self.engine.store.loadConfig()
                guard cfg.voiceMode == .agent, cfg.earlyStart else { return }
                if cfg.addressCheck && !SpeechAddressFilter.isAddressed(text).addressed { return }
                if SpeechAddressFilter.isInsertAnswer(text) { return }
                self.earlyTranscriptNormalized = SpeechAddressFilter.normalizedForComparison(text)
                self.submit(text)
            }
        }
        voice.onFinalTranscript = { [weak self] text in
            guard let self else { return }
            self.model.transcript = ""
            self.handleSpokenFinal(text)
        }
        voice.onNothingHeard = { [weak self] reason in
            self?.model.transcript = ""
            self?.model.replyText = "Heard nothing: \(reason)."
        }
        voice.onSpeakerRejected = { [weak self] score in
            self?.model.replyText = String(format: "Voice ID ignored non-owner speech (%.2f).", score)
        }
        LocalWatcherManager.shared.onStatusChange = { [weak self] summary in
            if let summary {
                self?.model.replyText = summary
            }
        }
        voice.onStateChange = { [weak self] listening in
            self?.model.isListening = listening
            if listening {
                self?.earlyTranscriptNormalized = nil
                self?.dictation.reset()
            }
        }
        voice.onAudioLevel = { [weak self] lvl in
            self?.model.audioLevel = lvl
        }
    }

    private func handleSpokenFinal(_ text: String) {
        let early = earlyTranscriptNormalized
        earlyTranscriptNormalized = nil

        Task { @MainActor in
            let cfg = await self.engine.store.loadConfig()
            if cfg.voiceMode == .dictate {
                let polishProvider: (any ModelProvider)? = cfg.dictationStyle == .polish
                    ? (try? ProviderFactory.make(spec: cfg.provider, allowCloud: cfg.allowCloud))
                    : nil
                let action = await self.dictation.handle(text, style: cfg.dictationStyle, provider: polishProvider)
                switch action {
                case .type(let chunk):
                    _ = await InputExecutor.execute(.type(chunk), mode: .drive, snapshot: nil)
                    self.model.replyText = "Typed: \(chunk)"
                case .erase(let count):
                    for _ in 0..<min(count, 4000) {
                        _ = await InputExecutor.execute(.press("backspace"), mode: .drive, snapshot: nil)
                    }
                    self.model.replyText = "Deleted \(count) chars."
                case .undo:
                    _ = await InputExecutor.execute(.press("cmd+z"), mode: .drive, snapshot: nil)
                    self.model.replyText = "Undid last edit."
                case .insertLastAnswer:
                    guard !self.lastAgentSummary.isEmpty else {
                        self.model.replyText = "No previous answer to insert."
                        return
                    }
                    _ = await InputExecutor.execute(.type(self.lastAgentSummary), mode: .drive, snapshot: nil)
                    self.model.replyText = "Inserted last answer."
                case .none:
                    break
                }
                return
            }

            if SpeechAddressFilter.isInsertAnswer(text) {
                guard !self.lastAgentSummary.isEmpty else {
                    self.model.replyText = "No previous answer to insert."
                    return
                }
                _ = await InputExecutor.execute(.type(self.lastAgentSummary), mode: .drive, snapshot: nil)
                self.model.replyText = "Inserted last answer."
                return
            }

            if cfg.addressCheck {
                let check = SpeechAddressFilter.isAddressed(text)
                if !check.addressed {
                    self.model.replyText = "Not for Glide: \(text)"
                    return
                }
            }

            let finalNorm = SpeechAddressFilter.normalizedForComparison(text)
            if let early, !early.isEmpty, early == finalNorm {
                return
            }
            if early != nil {
                await self.engine.cancel()
            }
            self.submit(text)
        }
    }

    // MARK: - OverlaySink & DaemonUIHandler

    nonisolated func showAnnotations(_ annotations: [GuideAnnotation]) async {
        await MainActor.run {
            if self.canvasPanel == nil { self.setupPanels() }
            self.model.annotations = annotations
            self.canvasPanel?.orderFrontRegardless()
        }
    }

    nonisolated func showNumbers(_ elements: [ScreenElement]) async {
        await MainActor.run {
            if self.canvasPanel == nil { self.setupPanels() }
            self.model.numberedElements = elements
            self.canvasPanel?.orderFrontRegardless()
        }
    }

    nonisolated func hideNumbers() async {
        await MainActor.run {
            self.model.numberedElements = []
            if self.model.annotations.isEmpty {
                self.canvasPanel?.orderOut(nil)
            }
        }
    }

    nonisolated func setStatus(title: String, active: Bool) async {
        await MainActor.run {
            self.model.statusTitle = title
            self.model.isWorking = active
            self.onAgentWorkingChanged?(active)
        }
    }

    nonisolated func toggleOverlay(listen: Bool) async {
        await MainActor.run {
            if listen {
                self.toggleVoice()
            } else if self.pillPanel?.isVisible == true {
                self.hidePill()
            } else {
                self.showPill(expanded: true)
            }
        }
    }

    nonisolated func clearAnnotations() async {
        await MainActor.run {
            self.model.annotations = []
            self.model.numberedElements = []
            self.canvasPanel?.orderOut(nil)
        }
    }
}
