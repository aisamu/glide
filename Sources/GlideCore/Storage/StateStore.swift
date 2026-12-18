import Darwin
import Foundation

/// Persists ONLY config, remembered preferences, saved workflows, per-app notes, and six-clock telemetry.
/// Never writes screen contents, screenshots, or conversation history to disk.
public actor StateStore {
    public let baseDirectory: URL
    public let memory: MemoryStore
    private let configURL: URL
    private let workflowsURL: URL
    private let notesURL: URL
    private let preferencesURL: URL
    private let telemetryURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    private struct FileStamp: Equatable {
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: Int64
    }

    private var cachedConfig: GlideConfig?
    private var cachedConfigStamp: FileStamp?
    private var cachedWorkflows: [SavedWorkflow]?
    private var cachedWorkflowsStamp: FileStamp?

    public init(baseDirectory: URL? = nil) {
        let dir = baseDirectory ?? {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            return appSupport.appendingPathComponent("Glide", isDirectory: true)
        }()
        self.baseDirectory = dir
        self.memory = MemoryStore(baseDirectory: dir)
        self.configURL = dir.appendingPathComponent("config.json")
        self.workflowsURL = dir.appendingPathComponent("workflows.json")
        self.notesURL = dir.appendingPathComponent("app-notes.json")
        self.preferencesURL = dir.appendingPathComponent("preferences.json")
        self.telemetryURL = dir.appendingPathComponent("runs.jsonl")

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec

        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private static func fileStamp(for url: URL) -> FileStamp? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return FileStamp(mtimeSec: st.st_mtimespec.tv_sec, mtimeNsec: st.st_mtimespec.tv_nsec, size: st.st_size)
    }

    public func loadConfig() -> GlideConfig {
        let stamp = Self.fileStamp(for: configURL)
        if let cached = cachedConfig, stamp == cachedConfigStamp {
            return cached
        }
        let cfg: GlideConfig
        if let data = try? Data(contentsOf: configURL),
           let decoded = try? decoder.decode(GlideConfig.self, from: data) {
            cfg = decoded
        } else {
            cfg = .defaultConfig()
        }
        cachedConfig = cfg
        cachedConfigStamp = stamp
        return cfg
    }

    public func saveConfig(_ config: GlideConfig) throws {
        let data = try encoder.encode(config)
        try writePrivate(data, to: configURL)
        cachedConfig = config
        cachedConfigStamp = Self.fileStamp(for: configURL)
    }

    public func loadWorkflows() -> [SavedWorkflow] {
        let stamp = Self.fileStamp(for: workflowsURL)
        if let cached = cachedWorkflows, stamp == cachedWorkflowsStamp {
            return cached
        }
        let items: [SavedWorkflow]
        if let data = try? Data(contentsOf: workflowsURL),
           let decoded = try? decoder.decode([SavedWorkflow].self, from: data) {
            items = decoded
        } else {
            items = Self.defaultWorkflows
        }
        cachedWorkflows = items
        cachedWorkflowsStamp = stamp
        return items
    }

    public func saveWorkflow(_ workflow: SavedWorkflow) throws {
        var all = loadWorkflows()
        if let idx = all.firstIndex(where: { $0.id == workflow.id || $0.trigger.lowercased() == workflow.trigger.lowercased() }) {
            all[idx] = workflow
        } else {
            all.append(workflow)
        }
        let data = try encoder.encode(all)
        try writePrivate(data, to: workflowsURL)
        cachedWorkflows = all
        cachedWorkflowsStamp = Self.fileStamp(for: workflowsURL)
    }

    public func deleteWorkflow(id: String) throws {
        var all = loadWorkflows()
        all.removeAll { $0.id == id || $0.name.lowercased() == id.lowercased() || $0.trigger.lowercased() == id.lowercased() }
        let data = try encoder.encode(all)
        try writePrivate(data, to: workflowsURL)
        cachedWorkflows = all
        cachedWorkflowsStamp = Self.fileStamp(for: workflowsURL)
    }

    public func loadAppNotes(for appName: String? = nil) -> [AppNote] {
        guard let data = try? Data(contentsOf: notesURL),
              let items = try? decoder.decode([AppNote].self, from: data) else {
            return []
        }
        guard let appName, !appName.isEmpty else { return items }
        let lower = appName.lowercased()
        return items.filter { $0.appName.lowercased() == lower || lower.contains($0.appName.lowercased()) }
    }

    public func addAppNote(appName: String, note: String) throws -> AppNote {
        var all = loadAppNotes()
        let perApp = all.filter { $0.appName.lowercased() == appName.lowercased() }
        if perApp.count >= 5 {
            if let oldest = perApp.first {
                all.removeAll { $0.id == oldest.id }
            }
        }
        let item = AppNote(appName: appName, note: note)
        all.append(item)
        let data = try encoder.encode(all)
        try writePrivate(data, to: notesURL)
        return item
    }

    public func deleteAppNote(idOrApp: String) throws {
        var all = loadAppNotes()
        let lower = idOrApp.lowercased()
        all.removeAll { $0.id == idOrApp || $0.appName.lowercased() == lower }
        let data = try encoder.encode(all)
        try writePrivate(data, to: notesURL)
    }

    public func loadPreferences() -> [String] {
        guard let data = try? Data(contentsOf: preferencesURL),
              let items = try? decoder.decode([String].self, from: data) else {
            return []
        }
        return items
    }

    public func addPreference(_ pref: String) throws {
        var all = loadPreferences()
        let clean = pref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !all.contains(clean) else { return }
        all.append(clean)
        let data = try encoder.encode(all)
        try writePrivate(data, to: preferencesURL)
    }

    public func removePreference(_ pref: String) throws {
        var all = loadPreferences()
        all.removeAll { $0 == pref }
        let data = try encoder.encode(all)
        try writePrivate(data, to: preferencesURL)
    }

    public func appendTelemetry(_ record: SixClockRecord) {
        var scrubbed = record
        scrubbed.request = SecretScrubber.scrub(record.request)
        if let cmd = record.command {
            scrubbed.command = SecretScrubber.scrub(cmd)
        }
        let compactEnc = JSONEncoder()
        compactEnc.dateEncodingStrategy = .iso8601
        guard let data = try? compactEnc.encode(scrubbed),
              let line = String(data: data, encoding: .utf8) else { return }
        let payload = Data((line + "\n").utf8)
        if FileManager.default.fileExists(atPath: telemetryURL.path),
           let handle = try? FileHandle(forWritingTo: telemetryURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: payload)
        } else {
            try? writePrivate(payload, to: telemetryURL)
        }
    }

    public func recentTelemetry(limit: Int = 50) -> [SixClockRecord] {
        guard let text = try? String(contentsOf: telemetryURL, encoding: .utf8) else { return [] }
        let lines = text.split(separator: "\n").suffix(limit)
        return lines.compactMap { line in
            try? decoder.decode(SixClockRecord.self, from: Data(line.utf8))
        }
    }

    private func writePrivate(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public static let defaultWorkflows: [SavedWorkflow] = [
        SavedWorkflow(
            name: "Split Focus",
            trigger: "split focus",
            description: "Tile the current app left and open Raycast clipboard",
            steps: ["tile left"]
        ),
        SavedWorkflow(
            name: "Find on Page",
            trigger: "find on page",
            description: "Press Cmd+F and search for {{arg}}",
            steps: ["press cmd+f", "type \"{{arg}}\"", "press return"]
        ),
        SavedWorkflow(
            name: "Raycast Confetti",
            trigger: "celebrate",
            description: "Trigger Raycast confetti",
            steps: ["raycast raycast://confetti"]
        ),
    ]
}
