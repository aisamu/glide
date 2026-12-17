import AppKit
import Foundation

/// Tier-2 macOS semantic bridge: apps, URLs, Raycast deeplinks, Apple Shortcuts, Spotlight, and AppleScript.
/// Always runs subprocesses with `SecretScrubber.sanitizedEnvironment()`.
public enum MacOSBridge {
    public static func openApp(_ name: String) -> (ok: Bool, message: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, "Empty app name.") }

        // Handle special macOS folder aliases locally (like "downloads", "desktop", "documents").
        let folderAliases: [String: FileManager.SearchPathDirectory] = [
            "downloads": .downloadsDirectory,
            "desktop": .desktopDirectory,
            "documents": .documentDirectory,
            "applications": .applicationDirectory,
        ]
        if let dir = folderAliases[trimmed.lowercased()],
           let url = FileManager.default.urls(for: dir, in: .userDomainMask).first {
            NSWorkspace.shared.open(url)
            return (true, "Opened \(trimmed).")
        }

        // Fast path: if already running, activate immediately without spawning `open`.
        let compactTarget = trimmed.lowercased().replacingOccurrences(of: " ", with: "")
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            let n = ($0.localizedName?.lowercased() ?? "")
            return n == trimmed.lowercased() || n.replacingOccurrences(of: " ", with: "") == compactTarget
        }) {
            running.activate(options: [.activateAllWindows])
            return (true, "Focused \(running.localizedName ?? trimmed).")
        }

        // Common spoken two-word app aliases (e.g. "text edit" -> "TextEdit").
        let appAliases: [String: String] = [
            "textedit": "TextEdit",
            "systemsettings": "System Settings",
            "activitymonitor": "Activity Monitor",
            "appstore": "App Store",
            "voicememos": "Voice Memos",
            "quicktimeplayer": "QuickTime Player",
            "visualstudiocode": "Visual Studio Code",
            "vscode": "Visual Studio Code",
        ]
        let resolvedName = appAliases[compactTarget] ?? trimmed

        let res = runProcess("/usr/bin/open", args: ["-a", resolvedName])
        if res.exitCode == 0 {
            return (true, "Opened \(resolvedName).")
        }
        return (false, "Could not open app '\(trimmed)': \(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    public static func focusApp(_ name: String) -> (ok: Bool, message: String) {
        let lower = name.lowercased()
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            ($0.localizedName?.lowercased() ?? "") == lower ||
            ($0.localizedName?.lowercased().contains(lower) ?? false)
        }) {
            running.activate(options: [.activateAllWindows])
            return (true, "Focused \(running.localizedName ?? name).")
        }
        return openApp(name)
    }

    public static func openURL(_ raw: String) -> (ok: Bool, message: String) {
        var str = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !str.contains("://") {
            str = "https://" + str
        }
        guard let url = URL(string: str),
              let scheme = url.scheme?.lowercased(),
              ["http", "https", "raycast", "x-apple.systempreferences", "mailto", "file", "shortcuts"].contains(scheme) else {
            return (false, "Refused invalid or disallowed URL scheme: \(raw)")
        }
        let ok = NSWorkspace.shared.open(url)
        return (ok, ok ? "Opened \(str)." : "Failed to open \(str).")
    }

    public static func openRaycast(_ raw: String) -> (ok: Bool, message: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlStr: String
        if trimmed.hasPrefix("raycast://") {
            urlStr = trimmed
        } else {
            urlStr = "raycast://extensions/" + trimmed
        }
        return openURL(urlStr)
    }

    public static func runShortcut(name: String, input: String? = nil) -> (ok: Bool, message: String) {
        var args = ["run", name]
        var tempFile: URL?
        if let input, !input.isEmpty {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("glide-sc-\(UUID().uuidString).txt")
            try? input.write(to: tmp, atomically: true, encoding: .utf8)
            args.append(contentsOf: ["--input-path", tmp.path])
            tempFile = tmp
        }
        defer { if let tempFile { try? FileManager.default.removeItem(at: tempFile) } }
        let res = runProcess("/usr/bin/shortcuts", args: args)
        if res.exitCode == 0 {
            let out = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return (true, out.isEmpty ? "Ran shortcut '\(name)'." : out)
        }
        return (false, "Shortcut '\(name)' failed: \(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    public static func listShortcuts() -> [String] {
        let res = runProcess("/usr/bin/shortcuts", args: ["list"])
        guard res.exitCode == 0 else { return [] }
        return res.stdout.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    public static func spotlightSearch(query: String, limit: Int = 8) -> [String] {
        let safe = query.replacingOccurrences(of: "\"", with: "")
        let res = runProcess("/usr/bin/mdfind", args: ["-name", safe])
        guard res.exitCode == 0 else { return [] }
        return Array(res.stdout.split(separator: "\n").prefix(limit).map(String.init))
    }

    public static func runProcess(_ launchPath: String, args: [String], timeout: TimeInterval = 10) -> (exitCode: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: launchPath)
        proc.arguments = args
        proc.environment = SecretScrubber.sanitizedEnvironment()

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            return (-1, "", error.localizedDescription)
        }

        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if proc.isRunning {
            proc.terminate()
            return (-2, "", "Timed out after \(Int(timeout))s")
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        return (
            proc.terminationStatus,
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? ""
        )
    }
}
