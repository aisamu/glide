import Foundation

public enum VoiceMode: String, Codable, Sendable, CaseIterable {
    /// Spoken utterances are routed to the desktop agent.
    case agent
    /// Spoken utterances are typed into the focused application.
    case dictate

    public var displayName: String {
        switch self {
        case .agent: return "Agent"
        case .dictate: return "Dictate"
        }
    }
}

public enum DictationStyle: String, Codable, Sendable, CaseIterable {
    /// Types recognized words as spoken.
    case verbatim
    /// Removes fillers, noise tags, stutters, and converts spoken punctuation.
    case clean
    /// Runs `clean`, then asks the configured model for a fast grammar-only pass (falls back to clean).
    case polish

    public var displayName: String {
        switch self {
        case .verbatim: return "Verbatim"
        case .clean: return "Clean"
        case .polish: return "Polish"
        }
    }
}

public struct GlideConfig: Codable, Sendable {
    public var provider: String
    public var deciderProvider: String?
    public var delegationMode: DelegationMode
    public var allowCloud: Bool
    public var maxTokensPerTask: Int
    public var maxStepsPerTask: Int
    public var maxImageWidth: Int
    public var jpegQuality: Double
    public var actMinConfidence: Double
    public var speakReplies: Bool
    public var sttEngine: String
    public var sttModel: String
    public var voiceLanguage: String
    public var whisperLocalURL: String?
    public var kokoroLocalURL: String?
    public var ttsVoice: String?
    public var ttsRate: Double
    public var voiceMode: VoiceMode
    public var dictationStyle: DictationStyle
    public var addressCheck: Bool
    public var earlyStart: Bool
    public var memoryEnabled: Bool
    public var preferExactLabels: Bool
    public var enableSpeculativePrep: Bool
    public var excludedBundleIDs: [String]
    public var customInstructions: String
    public var socketPath: String
    // Optional Tailscale / iPhone remote mirror & control server (never stores pairing token here; lives in Keychain).
    public var remoteEnabled: Bool
    public var remoteBindHost: String
    public var remotePort: Int
    public var remoteAllowedUsers: [String]
    public var remoteDefaultTier: String
    public var remoteKeepAwake: Bool
    // Opt-in local voice upgrades (all OFF by default; zero silent downloads & zero RAM when disabled).
    public var useSileroVAD: Bool
    public var useNeuralAEC: Bool
    public var useSmartTurn: Bool
    public var useVoiceID: Bool
    // Safety & provider options.
    public var mouseMoveKillSwitch: Bool
    public var openaiUseResponsesAPI: Bool
    public var openaiFastMode: Bool
    public var openaiWebSocketMode: Bool

    public static let defaultExcludedBundleIDs: [String] = PrivacyPolicy.defaultExcludedBundleIDs

    public static func defaultSocketPath() -> String {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return caches.appendingPathComponent("dev.glide/daemon.sock").path
    }

    public static func defaultConfig() -> GlideConfig {
        GlideConfig(
            provider: recommendedDefaultProvider(),
            deciderProvider: nil,
            delegationMode: .review,
            allowCloud: false,
            maxTokensPerTask: 12_000,
            maxStepsPerTask: 15,
            maxImageWidth: 1024,
            jpegQuality: 0.68,
            actMinConfidence: 0.72,
            speakReplies: false,
            sttEngine: "fluidaudio",
            sttModel: "ultra",
            voiceLanguage: Locale.current.identifier,
            whisperLocalURL: nil,
            kokoroLocalURL: nil,
            ttsVoice: nil,
            ttsRate: 1.0,
            voiceMode: .agent,
            dictationStyle: .clean,
            addressCheck: true,
            earlyStart: true,
            memoryEnabled: true,
            preferExactLabels: true,
            enableSpeculativePrep: false,
            excludedBundleIDs: defaultExcludedBundleIDs,
            customInstructions: "",
            socketPath: defaultSocketPath(),
            remoteEnabled: false,
            remoteBindHost: "127.0.0.1",
            remotePort: 7842,
            remoteAllowedUsers: [],
            remoteDefaultTier: "tiles",
            remoteKeepAwake: false,
            useSileroVAD: false,
            useNeuralAEC: false,
            useSmartTurn: false,
            useVoiceID: false,
            mouseMoveKillSwitch: true,
            openaiUseResponsesAPI: true,
            openaiFastMode: false,
            openaiWebSocketMode: false
        )
    }

    public static func hardwareProfileName() -> String {
        let gb = ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024)
        if gb >= 32 { return "max" }
        if gb >= 16 { return "balanced" }
        return "tiny"
    }

    public static func recommendedDefaultProvider() -> String {
        if AppleIntelligenceProvider.isAvailable {
            return "apple:foundation"
        }
        switch hardwareProfileName() {
        case "max": return "ollama:qwen3.5:27b"
        case "balanced": return "ollama:qwen3.5:4b"
        default: return "ollama:qwen3.5:2b"
        }
    }

    public init(
        provider: String,
        deciderProvider: String? = nil,
        delegationMode: DelegationMode = .review,
        allowCloud: Bool = false,
        maxTokensPerTask: Int = 12_000,
        maxStepsPerTask: Int = 15,
        maxImageWidth: Int = 1024,
        jpegQuality: Double = 0.68,
        actMinConfidence: Double = 0.72,
        speakReplies: Bool = false,
        sttEngine: String = "fluidaudio",
        sttModel: String = "ultra",
        voiceLanguage: String = Locale.current.identifier,
        whisperLocalURL: String? = nil,
        kokoroLocalURL: String? = nil,
        ttsVoice: String? = nil,
        ttsRate: Double = 1.0,
        voiceMode: VoiceMode = .agent,
        dictationStyle: DictationStyle = .clean,
        addressCheck: Bool = true,
        earlyStart: Bool = true,
        memoryEnabled: Bool = true,
        preferExactLabels: Bool = true,
        enableSpeculativePrep: Bool = false,
        excludedBundleIDs: [String] = GlideConfig.defaultExcludedBundleIDs,
        customInstructions: String = "",
        socketPath: String = GlideConfig.defaultSocketPath(),
        remoteEnabled: Bool = false,
        remoteBindHost: String = "127.0.0.1",
        remotePort: Int = 7842,
        remoteAllowedUsers: [String] = [],
        remoteDefaultTier: String = "tiles",
        remoteKeepAwake: Bool = false,
        useSileroVAD: Bool = false,
        useNeuralAEC: Bool = false,
        useSmartTurn: Bool = false,
        useVoiceID: Bool = false,
        mouseMoveKillSwitch: Bool = true,
        openaiUseResponsesAPI: Bool = true,
        openaiFastMode: Bool = false,
        openaiWebSocketMode: Bool = false
    ) {
        self.provider = provider
        self.deciderProvider = deciderProvider
        self.delegationMode = delegationMode
        self.allowCloud = allowCloud
        self.maxTokensPerTask = maxTokensPerTask
        self.maxStepsPerTask = maxStepsPerTask
        self.maxImageWidth = maxImageWidth
        self.jpegQuality = jpegQuality
        self.actMinConfidence = actMinConfidence
        self.speakReplies = speakReplies
        self.sttEngine = sttEngine
        self.sttModel = sttModel
        self.voiceLanguage = voiceLanguage
        self.whisperLocalURL = whisperLocalURL
        self.kokoroLocalURL = kokoroLocalURL
        self.ttsVoice = ttsVoice
        self.ttsRate = ttsRate
        self.voiceMode = voiceMode
        self.dictationStyle = dictationStyle
        self.addressCheck = addressCheck
        self.earlyStart = earlyStart
        self.memoryEnabled = memoryEnabled
        self.preferExactLabels = preferExactLabels
        self.enableSpeculativePrep = enableSpeculativePrep
        self.excludedBundleIDs = excludedBundleIDs
        self.customInstructions = customInstructions
        self.socketPath = socketPath
        self.remoteEnabled = remoteEnabled
        self.remoteBindHost = remoteBindHost
        self.remotePort = remotePort
        self.remoteAllowedUsers = remoteAllowedUsers
        self.remoteDefaultTier = remoteDefaultTier
        self.remoteKeepAwake = remoteKeepAwake
        self.useSileroVAD = useSileroVAD
        self.useNeuralAEC = useNeuralAEC
        self.useSmartTurn = useSmartTurn
        self.useVoiceID = useVoiceID
        self.mouseMoveKillSwitch = mouseMoveKillSwitch
        self.openaiUseResponsesAPI = openaiUseResponsesAPI
        self.openaiFastMode = openaiFastMode
        self.openaiWebSocketMode = openaiWebSocketMode
    }

    public init(from decoder: Decoder) throws {
        let d = Self.defaultConfig()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.provider = (try? c.decode(String.self, forKey: .provider)) ?? d.provider
        self.deciderProvider = try? c.decodeIfPresent(String.self, forKey: .deciderProvider)
        self.delegationMode = (try? c.decode(DelegationMode.self, forKey: .delegationMode)) ?? d.delegationMode
        self.allowCloud = (try? c.decode(Bool.self, forKey: .allowCloud)) ?? d.allowCloud
        self.maxTokensPerTask = (try? c.decode(Int.self, forKey: .maxTokensPerTask)) ?? d.maxTokensPerTask
        self.maxStepsPerTask = (try? c.decode(Int.self, forKey: .maxStepsPerTask)) ?? d.maxStepsPerTask
        self.maxImageWidth = (try? c.decode(Int.self, forKey: .maxImageWidth)) ?? d.maxImageWidth
        self.jpegQuality = (try? c.decode(Double.self, forKey: .jpegQuality)) ?? d.jpegQuality
        self.actMinConfidence = (try? c.decode(Double.self, forKey: .actMinConfidence)) ?? d.actMinConfidence
        self.speakReplies = (try? c.decode(Bool.self, forKey: .speakReplies)) ?? d.speakReplies
        self.sttEngine = (try? c.decode(String.self, forKey: .sttEngine)) ?? d.sttEngine
        self.sttModel = (try? c.decode(String.self, forKey: .sttModel)) ?? d.sttModel
        self.voiceLanguage = (try? c.decode(String.self, forKey: .voiceLanguage)) ?? d.voiceLanguage
        self.whisperLocalURL = try? c.decodeIfPresent(String.self, forKey: .whisperLocalURL)
        self.kokoroLocalURL = try? c.decodeIfPresent(String.self, forKey: .kokoroLocalURL)
        self.ttsVoice = try? c.decodeIfPresent(String.self, forKey: .ttsVoice)
        self.ttsRate = (try? c.decode(Double.self, forKey: .ttsRate)) ?? d.ttsRate
        self.voiceMode = (try? c.decode(VoiceMode.self, forKey: .voiceMode)) ?? d.voiceMode
        self.dictationStyle = (try? c.decode(DictationStyle.self, forKey: .dictationStyle)) ?? d.dictationStyle
        self.addressCheck = (try? c.decode(Bool.self, forKey: .addressCheck)) ?? d.addressCheck
        self.earlyStart = (try? c.decode(Bool.self, forKey: .earlyStart)) ?? d.earlyStart
        self.memoryEnabled = (try? c.decode(Bool.self, forKey: .memoryEnabled)) ?? d.memoryEnabled
        self.preferExactLabels = (try? c.decode(Bool.self, forKey: .preferExactLabels)) ?? d.preferExactLabels
        self.enableSpeculativePrep = (try? c.decode(Bool.self, forKey: .enableSpeculativePrep)) ?? d.enableSpeculativePrep
        self.excludedBundleIDs = (try? c.decode([String].self, forKey: .excludedBundleIDs)) ?? d.excludedBundleIDs
        self.customInstructions = (try? c.decode(String.self, forKey: .customInstructions)) ?? d.customInstructions
        self.socketPath = (try? c.decode(String.self, forKey: .socketPath)) ?? d.socketPath
        self.remoteEnabled = (try? c.decode(Bool.self, forKey: .remoteEnabled)) ?? d.remoteEnabled
        self.remoteBindHost = (try? c.decode(String.self, forKey: .remoteBindHost)) ?? d.remoteBindHost
        self.remotePort = (try? c.decode(Int.self, forKey: .remotePort)) ?? d.remotePort
        self.remoteAllowedUsers = (try? c.decode([String].self, forKey: .remoteAllowedUsers)) ?? d.remoteAllowedUsers
        self.remoteDefaultTier = (try? c.decode(String.self, forKey: .remoteDefaultTier)) ?? d.remoteDefaultTier
        self.remoteKeepAwake = (try? c.decode(Bool.self, forKey: .remoteKeepAwake)) ?? d.remoteKeepAwake
        self.useSileroVAD = (try? c.decode(Bool.self, forKey: .useSileroVAD)) ?? d.useSileroVAD
        self.useNeuralAEC = (try? c.decode(Bool.self, forKey: .useNeuralAEC)) ?? d.useNeuralAEC
        self.useSmartTurn = (try? c.decode(Bool.self, forKey: .useSmartTurn)) ?? d.useSmartTurn
        self.useVoiceID = (try? c.decode(Bool.self, forKey: .useVoiceID)) ?? d.useVoiceID
        self.mouseMoveKillSwitch = (try? c.decode(Bool.self, forKey: .mouseMoveKillSwitch)) ?? d.mouseMoveKillSwitch
        self.openaiUseResponsesAPI = (try? c.decode(Bool.self, forKey: .openaiUseResponsesAPI)) ?? d.openaiUseResponsesAPI
        self.openaiFastMode = (try? c.decode(Bool.self, forKey: .openaiFastMode)) ?? d.openaiFastMode
        self.openaiWebSocketMode = (try? c.decode(Bool.self, forKey: .openaiWebSocketMode)) ?? d.openaiWebSocketMode
    }
}

public struct SavedWorkflow: Codable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var trigger: String
    public var description: String
    /// DSL lines; supports `{{arg}}` or `{{1}}` placeholder substitution.
    public var steps: [String]

    public init(id: String = UUID().uuidString, name: String, trigger: String, description: String = "", steps: [String]) {
        self.id = id
        self.name = name
        self.trigger = trigger
        self.description = description
        self.steps = steps
    }

    public func render(argument: String?) -> [ActionCommand] {
        let arg = argument ?? ""
        return steps.compactMap { raw in
            let expanded = raw
                .replacingOccurrences(of: "{{arg}}", with: arg)
                .replacingOccurrences(of: "{{1}}", with: arg)
            return ActionCommand.parse(line: expanded)
        }
    }
}

public struct AppNote: Codable, Sendable, Identifiable {
    public var id: String
    public var appName: String
    public var note: String
    public var createdAt: Date

    public init(id: String = UUID().uuidString, appName: String, note: String, createdAt: Date = Date()) {
        self.id = id
        self.appName = appName
        self.note = note
        self.createdAt = createdAt
    }
}

/// Six-clock latency record (Freefall-inspired) written to local JSONL.
/// Never stores screen pixels or private field values.
public struct SixClockRecord: Codable, Sendable {
    public var timestamp: Date
    public var request: String
    public var tier: EscalationTier
    public var mode: DelegationMode
    public var command: String?
    public var outcome: String
    public var observeMs: Double
    public var transportMs: Double
    public var inferMs: Double
    public var dispatchMs: Double
    public var appResponseMs: Double
    public var feedbackMs: Double
    public var inputTokens: Int
    public var outputTokens: Int
    public var sentImage: Bool

    public var totalMs: Double {
        observeMs + transportMs + inferMs + dispatchMs + appResponseMs + feedbackMs
    }

    public init(
        timestamp: Date = Date(),
        request: String,
        tier: EscalationTier,
        mode: DelegationMode,
        command: String? = nil,
        outcome: String,
        observeMs: Double = 0,
        transportMs: Double = 0,
        inferMs: Double = 0,
        dispatchMs: Double = 0,
        appResponseMs: Double = 0,
        feedbackMs: Double = 0,
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        sentImage: Bool = false
    ) {
        self.timestamp = timestamp
        self.request = request
        self.tier = tier
        self.mode = mode
        self.command = command
        self.outcome = outcome
        self.observeMs = observeMs
        self.transportMs = transportMs
        self.inferMs = inferMs
        self.dispatchMs = dispatchMs
        self.appResponseMs = appResponseMs
        self.feedbackMs = feedbackMs
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.sentImage = sentImage
    }
}

public struct GuideAnnotation: Codable, Sendable, Identifiable {
    public var id: String
    public var shape: GuideShape
    public var frame: ScreenRect
    public var note: String?

    public init(id: String = UUID().uuidString, shape: GuideShape, frame: ScreenRect, note: String? = nil) {
        self.id = id
        self.shape = shape
        self.frame = frame
        self.note = note
    }
}
