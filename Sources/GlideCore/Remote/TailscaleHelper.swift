import Foundation

public struct TailscaleStatus: Codable, Sendable {
    public var installed: Bool
    public var cliPath: String?
    public var running: Bool
    public var backendState: String
    public var hostname: String?
    public var dnsName: String?
    public var tailnetIP: String?
    public var httpsURL: String?
    public var vncURL: String?
    public var error: String?

    public init(
        installed: Bool,
        cliPath: String? = nil,
        running: Bool = false,
        backendState: String = "Unknown",
        hostname: String? = nil,
        dnsName: String? = nil,
        tailnetIP: String? = nil,
        httpsURL: String? = nil,
        vncURL: String? = nil,
        error: String? = nil
    ) {
        self.installed = installed
        self.cliPath = cliPath
        self.running = running
        self.backendState = backendState
        self.hostname = hostname
        self.dnsName = dnsName
        self.tailnetIP = tailnetIP
        self.httpsURL = httpsURL
        self.vncURL = vncURL
        self.error = error
    }
}

/// Thin wrapper around the local `tailscale` CLI for MagicDNS discovery and `tailscale serve` HTTPS/WSS proxying.
public enum TailscaleHelper {
    public static func findCLI() -> String? {
        let candidates = [
            "/usr/local/bin/tailscale",
            "/opt/homebrew/bin/tailscale",
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func status(httpsPort: Int = 443) -> TailscaleStatus {
        guard let cli = findCLI() else {
            return TailscaleStatus(installed: false, backendState: "NotInstalled", error: "Tailscale CLI not found.")
        }
        let res = run(cli: cli, args: ["status", "--json"])
        guard res.exitCode == 0, let data = res.stdout.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let msg = res.stderr.isEmpty ? "Tailscale daemon is not running or unreachable." : res.stderr
            return TailscaleStatus(installed: true, cliPath: cli, running: false, backendState: "Stopped", error: msg)
        }
        let state = (json["BackendState"] as? String) ?? "Unknown"
        let selfNode = json["Self"] as? [String: Any]
        let rawHost = selfNode?["HostName"] as? String
        let host = (rawHost?.isEmpty == false) ? rawHost : nil
        let rawDNS = selfNode?["DNSName"] as? String
        let trimmedDNS = rawDNS?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let dns = (trimmedDNS?.isEmpty == false) ? trimmedDNS : nil
        let ips = (selfNode?["TailscaleIPs"] as? [String]) ?? []
        let ipv4 = ips.first { $0.contains(".") } ?? ips.first
        let running = state == "Running"
        var httpsURL: String? = nil
        var vncURL: String? = nil
        if let dns, !dns.isEmpty {
            httpsURL = httpsPort == 443 ? "https://\(dns)" : "https://\(dns):\(httpsPort)"
            vncURL = "vnc://\(dns)"
        } else if let ipv4 {
            vncURL = "vnc://\(ipv4)"
        }
        return TailscaleStatus(
            installed: true,
            cliPath: cli,
            running: running,
            backendState: state,
            hostname: host,
            dnsName: dns,
            tailnetIP: ipv4,
            httpsURL: httpsURL,
            vncURL: vncURL
        )
    }

    public static func enableServe(localPort: Int, httpsPort: Int = 443) -> (ok: Bool, output: String) {
        guard let cli = findCLI() else { return (false, "Tailscale CLI not found.") }
        let res = run(cli: cli, args: ["serve", "--bg", "--https=\(httpsPort)", "http://127.0.0.1:\(localPort)"])
        let out = [res.stdout, res.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
        return (res.exitCode == 0, out.isEmpty ? (res.exitCode == 0 ? "Tailscale Serve enabled." : "Failed to enable Tailscale Serve.") : out)
    }

    public static func disableServe(httpsPort: Int = 443) -> (ok: Bool, output: String) {
        guard let cli = findCLI() else { return (false, "Tailscale CLI not found.") }
        let res = run(cli: cli, args: ["serve", "--https=\(httpsPort)", "off"])
        let out = [res.stdout, res.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
        return (res.exitCode == 0, out.isEmpty ? (res.exitCode == 0 ? "Tailscale Serve disabled." : "Failed to disable Tailscale Serve.") : out)
    }

    private static func run(cli: String, args: [String]) -> (exitCode: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: cli)
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return (1, "", error.localizedDescription)
        }
        let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (proc.terminationStatus, out, err)
    }
}
