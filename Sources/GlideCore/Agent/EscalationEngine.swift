import Foundation

public struct AgentStepResult: Codable, Sendable {
    public var tier: EscalationTier
    public var command: String
    public var message: String
    public var ok: Bool
    public var requiresConfirmation: Bool
    public var confirmationReason: String?
    public var riskLevel: RiskLevel?
    public var targetFrame: ScreenRect?
    public var annotation: GuideAnnotation?
    public var inputTokens: Int
    public var outputTokens: Int
    public var sentImage: Bool
    public var usedBackgroundAX: Bool
    public var latencyMs: Double

    public init(
        tier: EscalationTier,
        command: String,
        message: String,
        ok: Bool,
        requiresConfirmation: Bool = false,
        confirmationReason: String? = nil,
        riskLevel: RiskLevel? = nil,
        targetFrame: ScreenRect? = nil,
        annotation: GuideAnnotation? = nil,
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        sentImage: Bool = false,
        usedBackgroundAX: Bool = false,
        latencyMs: Double = 0
    ) {
        self.tier = tier
        self.command = command
        self.message = message
        self.ok = ok
        self.requiresConfirmation = requiresConfirmation
        self.confirmationReason = confirmationReason
        self.riskLevel = riskLevel
        self.targetFrame = targetFrame
        self.annotation = annotation
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.sentImage = sentImage
        self.usedBackgroundAX = usedBackgroundAX
        self.latencyMs = latencyMs
    }
}

public struct AgentRunResponse: Codable, Sendable {
    public var request: String
    public var tier: EscalationTier
    public var mode: DelegationMode
    public var summary: String
    public var steps: [AgentStepResult]
    public var totalInputTokens: Int
    public var totalOutputTokens: Int
    public var sentImage: Bool
    public var totalMs: Double
    public var annotations: [GuideAnnotation]
    public var pendingCommand: String?
    public var pendingReason: String?
}

public protocol OverlaySink: Sendable {
    func showAnnotations(_ annotations: [GuideAnnotation]) async
    func showNumbers(_ elements: [ScreenElement]) async
    func hideNumbers() async
    func setStatus(title: String, active: Bool) async
}

/// The 7-tier Glide Escalation Engine.
/// Always stops at the lowest (fastest, cheapest, most private) tier that can satisfy the request.
public actor EscalationEngine {
    public let perception: PerceptionEngine
    public let router: LocalCommandRouter
    public let safety: SafetyGate
    public let store: StateStore
    public let practice: PracticeSandbox
    private var overlaySink: (any OverlaySink)?
    private var cancelled = false
    private var runningSummary = ""
    private var lastSnapshot: ScreenSnapshot?

    public init(
        perception: PerceptionEngine = PerceptionEngine(),
        router: LocalCommandRouter = LocalCommandRouter(),
        safety: SafetyGate = SafetyGate(),
        store: StateStore = StateStore(),
        practice: PracticeSandbox = PracticeSandbox()
    ) {
        self.perception = perception
        self.router = router
        self.safety = safety
        self.store = store
        self.practice = practice
    }

    public func setOverlaySink(_ sink: (any OverlaySink)?) {
        self.overlaySink = sink
    }

    public func cancel() {
        cancelled = true
    }

    public func clearSession() {
        cancelled = false
        runningSummary = ""
        lastSnapshot = nil
        Task {
            await perception.reset()
            await safety.resetTask()
        }
    }

    /// Executes a user instruction through the 7-tier escalation ladder.
    public func run(
        request rawRequest: String,
        modeOverride: DelegationMode? = nil,
        providerOverride: String? = nil,
        practiceMode: Bool = false,
        autoApprove: Bool = false,
        forceVision: Bool = false
    ) async -> AgentRunResponse {
        cancelled = false
        let start = CFAbsoluteTimeGetCurrent()
        let config = await store.loadConfig()
        let mode = modeOverride ?? config.delegationMode
        let workflows = await store.loadWorkflows()
        await safety.resetTask()
        await overlaySink?.setStatus(title: String(rawRequest.prefix(40)), active: true)
        defer {
            Task { [overlaySink] in await overlaySink?.setStatus(title: "", active: false) }
        }

        // --- TIER 0 (special): Multi-step Undo/Rewind & Zero-Token Local Screen Watchers ---
        if !practiceMode {
            let cleanDirect = await router.stripPoliteness(rawRequest)
            if ActionJournal.isRewindCommand(cleanDirect) {
                let msg = await ActionJournal.shared.rewindLastTask()
                return finalize(
                    request: rawRequest, tier: .localGrammar, mode: mode, summary: msg,
                    steps: [AgentStepResult(tier: .localGrammar, command: "undo", message: msg, ok: true, latencyMs: elapsedMs(start))],
                    annotations: [], inTok: 0, outTok: 0, sentImage: false, start: start
                )
            }
            if LocalWatcherManager.isCancelWatchersCommand(cleanDirect) {
                await MainActor.run { LocalWatcherManager.shared.cancelAll() }
                let msg = "Cancelled active screen watchers."
                return finalize(
                    request: rawRequest, tier: .localGrammar, mode: mode, summary: msg,
                    steps: [AgentStepResult(tier: .localGrammar, command: "watch cancel", message: msg, ok: true, latencyMs: elapsedMs(start))],
                    annotations: [], inTok: 0, outTok: 0, sentImage: false, start: start
                )
            }
            if let watchSpec = LocalWatcherManager.parseWatchCommand(cleanDirect) {
                if let followUp = watchSpec.followUpCommand,
                   SafetyGate.matchesHardBlockedCredential(followUp) || SecretScrubber.containsSecret(followUp) {
                    let msg = "Blocked screen watcher referencing sensitive or credential content."
                    return finalize(
                        request: rawRequest, tier: .localGrammar, mode: mode, summary: msg,
                        steps: [AgentStepResult(tier: .localGrammar, command: "watch", message: msg, ok: false, latencyMs: elapsedMs(start))],
                        annotations: [], inTok: 0, outTok: 0, sentImage: false, start: start
                    )
                }
                let overlayRef = overlaySink
                await MainActor.run {
                    LocalWatcherManager.shared.startWatcher(
                        watchSpec,
                        config: config,
                        onAlert: { alertMsg in
                            Task { await overlayRef?.setStatus(title: alertMsg, active: false) }
                        },
                        onTriggeredCommand: { followUp in
                            Task { [weak self] in
                                _ = await self?.run(request: followUp)
                            }
                        }
                    )
                }
                let msg = "Watching ($0 local): \(watchSpec.label)"
                return finalize(
                    request: rawRequest, tier: .localGrammar, mode: mode, summary: msg,
                    steps: [AgentStepResult(tier: .localGrammar, command: "watch", message: msg, ok: true, latencyMs: elapsedMs(start))],
                    annotations: [], inTok: 0, outTok: 0, sentImage: false, start: start
                )
            }

            let priorApp = AccessibilityReader.frontmostApp()
            let priorBid = priorApp?.bundleIdentifier
            let priorName = priorApp?.localizedName
            await MainActor.run {
                ActionJournal.shared.beginTask(command: rawRequest, priorFrontmostBundleID: priorBid, priorFrontmostName: priorName)
            }
        }
        defer {
            if !practiceMode {
                Task { @MainActor in _ = ActionJournal.shared.finishTask() }
            }
        }

        var steps: [AgentStepResult] = []
        var annotations: [GuideAnnotation] = []
        var totalIn = 0
        var totalOut = 0
        var sentImage = false
        var highestTier: EscalationTier = .localGrammar

        // --- TIER 0: Deterministic local grammar / workflows / repeats / tiling / Raycast ---
        if let localCommands = await router.route(rawRequest, workflows: workflows), !forceVision {
            var needsSnapshot = false
            for cmd in localCommands {
                switch cmd {
                case .clickIndex, .clickLabel, .guide, .showNumbers: needsSnapshot = true
                default: break
                }
            }

            var snap: ScreenSnapshot? = lastSnapshot
            if needsSnapshot {
                if practiceMode {
                    snap = await practice.snapshot()
                } else {
                    let obs = await perception.observe(config: config, includeOCR: false, includeImage: false)
                    snap = obs.snapshot
                    highestTier = max(highestTier, .accessibility)
                }
                lastSnapshot = snap
            }

            // Resolve clickLabel/guide targets: AX exact -> 1-token disambiguation -> AXMenuBar -> T3 Vision OCR.
            var resolvedCommands = localCommands
            var allResolved = true
            for (idx, cmd) in localCommands.enumerated() {
                let targetLabel: String?
                if case .clickLabel(let l) = cmd { targetLabel = l }
                else if case .guide(_, let t, _) = cmd { targetLabel = t }
                else { targetLabel = nil }

                if let label = targetLabel, let currentSnap = snap {
                    let ranked = AccessibilityReader.matchAll(query: label, in: currentSnap.elements)
                    if let top = ranked.first {
                        let ties = ranked.dropFirst().filter { $0.score == top.score && abs($0.element.frame.midX - top.element.frame.midX) > 12 }
                        if ties.isEmpty {
                            highestTier = max(highestTier, .accessibility)
                            continue
                        }
                        // Ambiguous AX ties (2-8 candidates): disambiguate in 1 single forward pass (1 token).
                        let candidateEls = Array(([top] + ties).prefix(8).map(\.element))
                        let deciderSpec = config.deciderProvider ?? config.provider
                        let decider = try? ProviderFactory.make(spec: deciderSpec, allowCloud: config.allowCloud, config: config)
                        let choice = await DecisionEngine.pick(
                            question: "Which control matches '\(rawRequest)'?",
                            candidates: candidateEls.map { $0.compactLine() },
                            provider: decider,
                            minConfidence: config.actMinConfidence
                        )
                        if choice.confidence >= config.actMinConfidence {
                            let picked = candidateEls[choice.choiceIndex]
                            if case .clickLabel = cmd {
                                resolvedCommands[idx] = .clickIndex(picked.index, clicks: 1)
                            }
                            highestTier = max(highestTier, .accessibility)
                            continue
                        }
                    }

                    // Check AXMenuBar (using AXLiveCache title index first) before touching ScreenCaptureKit/OCR.
                    if currentSnap.pid > 0 {
                        let hasMenuCache = AXLiveCache.shared.hasCachedMenuTitles(pid: currentSnap.pid)
                        if hasMenuCache {
                            if AXLiveCache.shared.cachedMenuMatch(pid: currentSnap.pid, query: label) {
                                highestTier = max(highestTier, .accessibility)
                                continue
                            }
                        } else {
                            let titles = AccessibilityReader.collectMenuTitles(pid: currentSnap.pid)
                            AXLiveCache.shared.cacheMenuTitles(pid: currentSnap.pid, titles: titles)
                            if AXLiveCache.shared.cachedMenuMatch(pid: currentSnap.pid, query: label) {
                                highestTier = max(highestTier, .accessibility)
                                continue
                            }
                        }
                    }

                    if !practiceMode && !currentSnap.usedOCR {
                        let ocrObs = await perception.observe(config: config, includeOCR: true, includeImage: false)
                        snap = ocrObs.snapshot
                        lastSnapshot = snap
                        highestTier = max(highestTier, .visionOCR)
                        let (ocrMatch, _) = AccessibilityReader.match(query: label, in: ocrObs.snapshot.elements)
                        if let exactHit = await perception.findOCRText(label, config: config) {
                            if case .clickLabel = cmd {
                                resolvedCommands[idx] = .clickPoint(x: exactHit.frame.midX, y: exactHit.frame.midY)
                            }
                        } else if ocrMatch == nil {
                            allResolved = false
                        }
                    } else {
                        allResolved = false
                    }
                }
            }

            if allResolved {
                for cmd in resolvedCommands {
                    if cancelled { break }
                    let effectiveMode = autoApprove ? (mode == .review ? .background : mode) : mode
                    let step = await dispatchCommand(
                        cmd,
                        tier: cmdTier(cmd, fallback: highestTier),
                        mode: effectiveMode,
                        snapshot: snap,
                        practiceMode: practiceMode,
                        config: config
                    )
                    steps.append(step)
                    if let ann = step.annotation { annotations.append(ann) }
                    if step.requiresConfirmation {
                        return finalize(
                            request: rawRequest, tier: highestTier, mode: mode,
                            summary: step.confirmationReason ?? step.message,
                            steps: steps, annotations: annotations,
                            inTok: 0, outTok: 0, sentImage: false, start: start,
                            pendingCommand: step.command, pendingReason: step.confirmationReason
                        )
                    }
                }
                let summary = steps.last?.message ?? "Done."
                return finalize(
                    request: rawRequest, tier: highestTier, mode: mode,
                    summary: summary, steps: steps, annotations: annotations,
                    inTok: 0, outTok: 0, sentImage: false, start: start
                )
            }
        }

        // --- TIER 1 (verb-less): Short 1-3 word utterance matching a unique enabled AX button (e.g. "Start", "Lap", "Stop") ---
        if !forceVision && config.preferExactLabels {
            let cleanShort = await router.stripPoliteness(rawRequest)
            let wordCount = cleanShort.split(separator: " ").count
            if wordCount >= 1 && wordCount <= 3 && !cleanShort.isEmpty {
                let snap: ScreenSnapshot
                if practiceMode {
                    snap = await practice.snapshot()
                } else {
                    snap = (await perception.observe(config: config, includeOCR: false, includeImage: false)).snapshot
                }
                let buttons = snap.elements.filter { $0.isEnabled && ["AXButton", "AXRadioButton", "AXTab", "AXCheckBox", "AXSwitch", "AXToggle"].contains($0.role) }
                let (match, isUnique) = AccessibilityReader.match(query: cleanShort, in: buttons)
                if let match, isUnique {
                    lastSnapshot = snap
                    let effectiveMode = autoApprove ? (mode == .review ? .background : mode) : mode
                    let step = await dispatchCommand(
                        .clickIndex(match.index, clicks: 1),
                        tier: .accessibility,
                        mode: effectiveMode,
                        snapshot: snap,
                        practiceMode: practiceMode,
                        config: config
                    )
                    steps.append(step)
                    return finalize(
                        request: rawRequest, tier: .accessibility, mode: mode,
                        summary: step.confirmationReason ?? step.message,
                        steps: steps, annotations: annotations,
                        inTok: 0, outTok: 0, sentImage: false, start: start,
                        pendingCommand: step.requiresConfirmation ? step.command : nil,
                        pendingReason: step.confirmationReason
                    )
                }
            }
        }

        // --- TIER 4 / TIER 5: Compact delta text planner -> optional ROI/SoM vision escalation ---
        let providerSpec = providerOverride ?? config.provider
        let provider: any ModelProvider
        do {
            provider = try ProviderFactory.make(spec: providerSpec, allowCloud: config.allowCloud, config: config)
        } catch {
            return finalize(
                request: rawRequest, tier: .textPlanner, mode: mode,
                summary: error.localizedDescription,
                steps: [AgentStepResult(tier: .textPlanner, command: "error", message: error.localizedDescription, ok: false)],
                annotations: [], inTok: 0, outTok: 0, sentImage: false, start: start
            )
        }

        var useVisionThisStep = forceVision
        var stepCount = 0
        var lastSummary = ""
        var prevSnapForDelta: ScreenSnapshot? = lastSnapshot

        while stepCount < config.maxStepsPerTask && !cancelled && (totalIn + totalOut) < config.maxTokensPerTask {
            stepCount += 1
            let obsSnap: ScreenSnapshot
            var jpeg: Data? = nil

            if practiceMode {
                obsSnap = await practice.snapshot()
            } else {
                let obs = await perception.observe(
                    config: config,
                    includeOCR: stepCount == 1 || useVisionThisStep,
                    includeImage: useVisionThisStep,
                    forceFullImage: forceVision && stepCount == 1,
                    annotateSoM: useVisionThisStep
                )
                obsSnap = obs.snapshot
                jpeg = obs.jpegData
            }
            lastSnapshot = obsSnap

            let rawDigest = obsSnap.deltaDigest(from: prevSnapForDelta)
            let digest = provider.isCloud ? SecretScrubber.scrub(rawDigest) : rawDigest
            prevSnapForDelta = obsSnap

            // Mark session web-tainted when observing browser content so SafetyGate enforces strict escalation checks.
            let appLow = obsSnap.appName.lowercased()
            if ["safari", "google chrome", "chrome", "brave browser", "arc", "firefox", "microsoft edge", "orion", "vivaldi", "opera", "zen"].contains(appLow) {
                await safety.markWebTainted()
            }

            let appNotes = await store.loadAppNotes(for: obsSnap.appName)
            let prefs = await store.loadPreferences()
            var promptParts: [String] = []
            if !config.customInstructions.isEmpty { promptParts.append("USER INSTRUCTIONS: \(config.customInstructions)") }
            if !prefs.isEmpty { promptParts.append("PREFERENCES: \(prefs.joined(separator: "; "))") }
            if !appNotes.isEmpty, let fencedNotes = MemoryStore.fenceAppNotes(appName: obsSnap.appName, notes: appNotes) {
                promptParts.append(fencedNotes)
            }
            if stepCount == 1 && config.memoryEnabled && !practiceMode,
               let memHint = await store.memory.hint(for: rawRequest, appName: obsSnap.appName) {
                promptParts.append(memHint)
            }
            if !runningSummary.isEmpty {
                let safeSummary = provider.isCloud ? SecretScrubber.scrub(runningSummary) : runningSummary
                promptParts.append("SO FAR: \(safeSummary)")
            }
            if mode == .guide { promptParts.append("MODE: guide (ONLY emit `guide`, `say`, or `done` commands)") }
            promptParts.append("GOAL: \(rawRequest)")
            promptParts.append("SCREEN:\n\(digest)")

            let currentTier: EscalationTier = (jpeg != nil) ? .roiVision : .textPlanner
            highestTier = max(highestTier, currentTier)
            if jpeg != nil { sentImage = true }
            useVisionThisStep = false

            let req = ModelRequest(
                systemPrompt: GlidePrompts.plannerSystem,
                userPrompt: promptParts.joined(separator: "\n\n"),
                jpegImage: jpeg,
                maxTokens: 256,
                temperature: 0.0
            )

            // Stream & execute each DSL command the instant its newline arrives (TTFT execution, retry once on error).
            let inferStart = CFAbsoluteTimeGetCurrent()
            var streamLinesCollected: [String] = []
            var parsedBatch: [ActionCommand] = []
            var finished = false
            var lineIndex = 0
            var streamFailedOnce = false

            while true {
                do {
                    for try await rawLine in provider.streamLines(req) {
                        if cancelled { break }
                        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !line.isEmpty else { continue }
                        streamLinesCollected.append(line)
                        guard let cmd = ActionCommand.parse(line: line) else { continue }
                        parsedBatch.append(cmd)

                        if case .needVision(let reason) = cmd {
                            useVisionThisStep = true
                            steps.append(AgentStepResult(tier: currentTier, command: cmd.dslLine, message: "Escalating to ROI vision: \(reason)", ok: true))
                            break
                        }
                        if case .ask(let q) = cmd {
                            lastSummary = q
                            steps.append(AgentStepResult(tier: currentTier, command: cmd.dslLine, message: q, ok: true))
                            finished = true
                            break
                        }
                        if case .done(let msg) = cmd {
                            lastSummary = msg.isEmpty ? (lastSummary.isEmpty ? "Done." : lastSummary) : msg
                            steps.append(AgentStepResult(tier: currentTier, command: cmd.dslLine, message: lastSummary, ok: true))
                            finished = true
                            break
                        }

                        let effectiveMode = autoApprove ? (mode == .review ? .background : mode) : mode
                        var step = await dispatchCommand(
                            cmd, tier: currentTier, mode: effectiveMode,
                            snapshot: obsSnap, practiceMode: practiceMode, config: config
                        )
                        if lineIndex == 0 {
                            step.sentImage = jpeg != nil
                            step.latencyMs += (CFAbsoluteTimeGetCurrent() - inferStart) * 1000.0
                        }
                        lineIndex += 1
                        steps.append(step)
                        if let ann = step.annotation { annotations.append(ann) }
                        foldSummary("\(cmd.dslLine) -> \(step.ok ? "ok" : "err")")

                        if step.requiresConfirmation {
                            return finalize(
                                request: rawRequest, tier: highestTier, mode: mode,
                                summary: step.confirmationReason ?? step.message,
                                steps: steps, annotations: annotations,
                                inTok: totalIn, outTok: totalOut, sentImage: sentImage, start: start,
                                pendingCommand: step.command, pendingReason: step.confirmationReason
                            )
                        }
                    }
                    break
                } catch {
                    if !streamFailedOnce && parsedBatch.isEmpty {
                        streamFailedOnce = true
                        continue
                    }
                    let msg = "Stopped: model failed (\(error.localizedDescription))."
                    steps.append(AgentStepResult(tier: currentTier, command: "error", message: msg, ok: false))
                    return finalize(
                        request: rawRequest, tier: highestTier, mode: mode, summary: msg,
                        steps: steps, annotations: annotations, inTok: totalIn, outTok: totalOut,
                        sentImage: sentImage, start: start
                    )
                }
            }

            let joined = streamLinesCollected.joined(separator: "\n")
            totalIn += max(0, (req.systemPrompt.count + req.userPrompt.count) / 4)
            totalOut += max(0, joined.count / 4)

            if parsedBatch.isEmpty {
                lastSummary = joined
                steps.append(AgentStepResult(
                    tier: currentTier, command: "say", message: joined, ok: true,
                    sentImage: jpeg != nil, latencyMs: (CFAbsoluteTimeGetCurrent() - inferStart) * 1000.0
                ))
                break
            }

            if !finished, await safety.checkBatchStall(commands: parsedBatch, frameHash: obsSnap.frameHash) {
                lastSummary = "Stopped: repeated the same action on an unchanged screen."
                break
            }

            if finished { break }
        }

        if !annotations.isEmpty {
            await overlaySink?.showAnnotations(annotations)
        }

        return finalize(
            request: rawRequest, tier: highestTier, mode: mode,
            summary: lastSummary.isEmpty ? (steps.last?.message ?? "Done.") : lastSummary,
            steps: steps, annotations: annotations,
            inTok: totalIn, outTok: totalOut, sentImage: sentImage, start: start
        )
    }

    /// Ask a question about the current screen (zero pixels unless AX+OCR is sparse or forceVision is true).
    public func ask(question: String, providerOverride: String? = nil, forceVision: Bool = false) async -> AgentRunResponse {
        let start = CFAbsoluteTimeGetCurrent()
        let config = await store.loadConfig()
        let obs = await perception.observe(config: config, includeOCR: true, includeImage: forceVision, forceFullImage: forceVision)
        let digest = SecretScrubber.scrub(obs.snapshot.compactDigest(maxElements: 120))
        let spec = providerOverride ?? config.provider

        do {
            let provider = try ProviderFactory.make(spec: spec, allowCloud: config.allowCloud, config: config)
            let req = ModelRequest(
                systemPrompt: GlidePrompts.askSystem,
                userPrompt: "QUESTION: \(question)\n\nSCREEN:\n\(digest)",
                jpegImage: obs.jpegData,
                maxTokens: 320,
                temperature: 0.1
            )
            let resp = try await provider.complete(req)
            let tier: EscalationTier = obs.jpegData != nil ? .roiVision : .textPlanner
            return finalize(
                request: question, tier: tier, mode: .guide, summary: resp.text,
                steps: [AgentStepResult(
                    tier: tier, command: "ask", message: resp.text, ok: true,
                    inputTokens: resp.inputTokens, outputTokens: resp.outputTokens,
                    sentImage: obs.jpegData != nil, latencyMs: resp.inferMs
                )],
                annotations: [], inTok: resp.inputTokens, outTok: resp.outputTokens,
                sentImage: obs.jpegData != nil, start: start
            )
        } catch {
            return finalize(
                request: question, tier: .textPlanner, mode: .guide, summary: error.localizedDescription,
                steps: [AgentStepResult(tier: .textPlanner, command: "ask", message: error.localizedDescription, ok: false)],
                annotations: [], inTok: 0, outTok: 0, sentImage: false, start: start
            )
        }
    }

    /// Executes a single direct `ActionCommand` (used by remote tap/scroll) through the exact same `SafetyGate`.
    public func executeDirect(_ command: ActionCommand, modeOverride: DelegationMode? = nil) async -> AgentRunResponse {
        let start = CFAbsoluteTimeGetCurrent()
        let config = await store.loadConfig()
        let mode = modeOverride ?? config.delegationMode
        let snap = lastSnapshot
        let tier = cmdTier(command, fallback: .localGrammar)
        let step = await dispatchCommand(command, tier: tier, mode: mode, snapshot: snap, practiceMode: false, config: config)
        return finalize(
            request: command.dslLine,
            tier: tier,
            mode: mode,
            summary: step.confirmationReason ?? step.message,
            steps: [step],
            annotations: step.annotation.map { [$0] } ?? [],
            inTok: 0,
            outTok: 0,
            sentImage: false,
            start: start,
            pendingCommand: step.requiresConfirmation ? step.command : nil,
            pendingReason: step.requiresConfirmation ? step.confirmationReason : nil
        )
    }

    /// Runs a single pre-approved DSL command directly (used by Raycast "Allow Once" / Overlay).
    public func approveAndExecute(
        dslLine: String,
        modeOverride: DelegationMode? = nil,
        allowForSession: Bool = false
    ) async -> AgentStepResult {
        guard let cmd = ActionCommand.parse(line: dslLine) else {
            return AgentStepResult(tier: .localGrammar, command: dslLine, message: "Invalid DSL command.", ok: false)
        }
        let config = await store.loadConfig()
        await safety.recordApproval()
        if allowForSession {
            _ = await safety.allowLastPendingForSession()
        }
        let snap: ScreenSnapshot
        if let existing = lastSnapshot {
            snap = existing
        } else {
            snap = (await perception.observe(config: config)).snapshot
        }

        // Stale-target guard on Allow Once (OpenSkydive / Opendive pattern).
        if case .clickIndex(let idx, _) = cmd, let el = snap.element(atIndex: idx) {
            if await perception.isTargetStale(pointX: el.frame.midX, pointY: el.frame.midY, config: config) {
                return AgentStepResult(tier: .accessibility, command: dslLine, message: "Aborted: target region changed since preview.", ok: false)
            }
        }
        let mode = modeOverride ?? .background
        let res = await InputExecutor.execute(cmd, mode: mode, snapshot: snap)
        return AgentStepResult(
            tier: .accessibility, command: dslLine, message: res.message, ok: res.ok,
            usedBackgroundAX: res.usedBackgroundAX, latencyMs: res.dispatchMs
        )
    }

    private func dispatchCommand(
        _ cmd: ActionCommand,
        tier: EscalationTier,
        mode: DelegationMode,
        snapshot: ScreenSnapshot?,
        practiceMode: Bool,
        config: GlideConfig
    ) async -> AgentStepResult {
        let start = CFAbsoluteTimeGetCurrent()

        switch cmd {
        case .showNumbers:
            let elements = snapshot?.elements ?? []
            await overlaySink?.showNumbers(elements)
            return AgentStepResult(tier: tier, command: cmd.dslLine, message: "Showing \(elements.count) numbered controls.", ok: true, latencyMs: elapsedMs(start))
        case .hideNumbers:
            await overlaySink?.hideNumbers()
            return AgentStepResult(tier: tier, command: cmd.dslLine, message: "Hidden numbered controls.", ok: true, latencyMs: elapsedMs(start))
        case .guide(let shape, let target, let note):
            let frame: ScreenRect
            if let idx = Int(target.replacingOccurrences(of: "#", with: "")), let el = snapshot?.element(atIndex: idx) {
                frame = el.frame
            } else if let snap = snapshot, let match = AccessibilityReader.match(query: target, in: snap.elements).best {
                frame = match.frame
            } else {
                frame = ScreenRect(x: 500, y: 300, width: 140, height: 40)
            }
            let ann = GuideAnnotation(shape: shape, frame: frame, note: note ?? target)
            await overlaySink?.showAnnotations([ann])
            return AgentStepResult(tier: tier, command: cmd.dslLine, message: "Highlighted '\(target)'.", ok: true, targetFrame: frame, annotation: ann, latencyMs: elapsedMs(start))
        case .say(let text):
            return AgentStepResult(tier: tier, command: cmd.dslLine, message: text, ok: true, latencyMs: elapsedMs(start))
        default:
            break
        }

        let decision = await safety.evaluate(
            command: cmd,
            mode: mode,
            snapshot: snapshot,
            excludedBundleIDs: config.excludedBundleIDs
        )
        switch decision {
        case .deny(let reason):
            return AgentStepResult(tier: tier, command: cmd.dslLine, message: reason, ok: false, latencyMs: elapsedMs(start))
        case .confirm(let reason, let risk):
            let targetFrame: ScreenRect?
            if case .clickIndex(let idx, _) = cmd { targetFrame = snapshot?.element(atIndex: idx)?.frame }
            else if case .clickLabel(let l) = cmd, let s = snapshot { targetFrame = AccessibilityReader.match(query: l, in: s.elements).best?.frame }
            else { targetFrame = nil }
            return AgentStepResult(
                tier: tier, command: cmd.dslLine, message: reason, ok: true,
                requiresConfirmation: true, confirmationReason: reason, riskLevel: risk,
                targetFrame: targetFrame, latencyMs: elapsedMs(start)
            )
        case .allow:
            if practiceMode {
                let msg = await practice.apply(cmd)
                return AgentStepResult(tier: tier, command: cmd.dslLine, message: msg, ok: true, usedBackgroundAX: true, latencyMs: elapsedMs(start))
            }
            if case .openURL(let urlStr) = cmd {
                let host = URL(string: urlStr.contains("://") ? urlStr : "https://\(urlStr)")?.host
                await safety.markWebTainted(host: host)
            }
            let res = await InputExecutor.execute(cmd, mode: mode, snapshot: snapshot)
            if res.ok {
                let targetBid = snapshot?.bundleIdentifier
                switch cmd {
                case .openURL(let urlStr):
                    await MainActor.run { ActionJournal.shared.record(.openedURL(url: urlStr)) }
                case .type(let txt):
                    await MainActor.run { ActionJournal.shared.record(.typedText(charCount: txt.count, bundleID: targetBid)) }
                default:
                    break
                }
            }
            return AgentStepResult(tier: tier, command: cmd.dslLine, message: res.message, ok: res.ok, usedBackgroundAX: res.usedBackgroundAX, latencyMs: res.dispatchMs)
        }
    }

    private func cmdTier(_ cmd: ActionCommand, fallback: EscalationTier) -> EscalationTier {
        switch cmd {
        case .tile, .openApp, .openURL, .focusApp, .shortcut, .raycast: return .macOSBridge
        case .scroll, .press, .hold, .wait: return .localGrammar
        case .menu: return .accessibility
        default: return fallback
        }
    }

    private func foldSummary(_ entry: String) {
        if runningSummary.isEmpty {
            runningSummary = entry
        } else {
            runningSummary += "; " + entry
            if runningSummary.count > 600 {
                runningSummary = "…" + String(runningSummary.suffix(560))
            }
        }
    }

    private func elapsedMs(_ start: CFAbsoluteTime) -> Double {
        (CFAbsoluteTimeGetCurrent() - start) * 1000.0
    }

    private func finalize(
        request: String,
        tier: EscalationTier,
        mode: DelegationMode,
        summary: String,
        steps: [AgentStepResult],
        annotations: [GuideAnnotation],
        inTok: Int,
        outTok: Int,
        sentImage: Bool,
        start: CFAbsoluteTime,
        pendingCommand: String? = nil,
        pendingReason: String? = nil
    ) -> AgentRunResponse {
        let totalMs = elapsedMs(start)
        let isOK = pendingCommand == nil && !cancelled && steps.last?.ok != false
        let rec = SixClockRecord(
            request: request,
            tier: tier,
            mode: mode,
            command: steps.last?.command,
            outcome: pendingCommand != nil ? "confirm" : (steps.last?.ok == false ? "error" : "ok"),
            dispatchMs: totalMs,
            inputTokens: inTok,
            outputTokens: outTok,
            sentImage: sentImage
        )
        let snapshotApp = lastSnapshot?.appName ?? ""
        let wasPractice = lastSnapshot?.isPractice == true
        let memory = store.memory
        Task {
            await store.appendTelemetry(rec)
            if !wasPractice && pendingCommand == nil && !steps.isEmpty {
                let cfg = await store.loadConfig()
                if cfg.memoryEnabled {
                    await memory.recordRun(request: request, appName: snapshotApp, steps: steps, summary: summary, ok: isOK)
                }
            }
        }
        return AgentRunResponse(
            request: request,
            tier: tier,
            mode: mode,
            summary: summary,
            steps: steps,
            totalInputTokens: inTok,
            totalOutputTokens: outTok,
            sentImage: sentImage,
            totalMs: totalMs,
            annotations: annotations,
            pendingCommand: pendingCommand,
            pendingReason: pendingReason
        )
    }
}
