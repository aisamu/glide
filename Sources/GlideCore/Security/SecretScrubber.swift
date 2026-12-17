import Foundation

public enum SecretScrubber {
    private static let patterns: [String] = [
        #"sk-[A-Za-z0-9_\-]{16,}"#,
        #"sk-ant-[A-Za-z0-9_\-]{16,}"#,
        #"sk-or-v1-[A-Za-z0-9_\-]{16,}"#,
        #"AIza[0-9A-Za-z_\-]{20,}"#,
        #"gsk_[A-Za-z0-9]{20,}"#,
        #"Bearer\s+[A-Za-z0-9_\-\.]{12,}"#,
        #"([?&](?:key|api_key|token|secret)=)[^&\s]+"#,
    ]

    public static func scrub(_ input: String, extraSecrets: [String] = []) -> String {
        var out = input
        for secret in extraSecrets where secret.count >= 8 {
            out = out.replacingOccurrences(of: secret, with: "[REDACTED]")
        }
        for pattern in patterns {
            if pattern.contains("([?&]") {
                out = out.replacingOccurrences(of: pattern, with: "$1[REDACTED]", options: .regularExpression)
            } else if pattern.hasPrefix("Bearer") {
                out = out.replacingOccurrences(of: pattern, with: "Bearer [REDACTED]", options: .regularExpression)
            } else {
                out = out.replacingOccurrences(of: pattern, with: "[REDACTED]", options: .regularExpression)
            }
        }
        return out
    }

    /// Returns a sanitized environment dictionary for child processes without secret-named vars.
    public static func sanitizedEnvironment(base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        let blockedTokens = ["KEY", "SECRET", "TOKEN", "PASSWORD", "PASSWD", "CREDENTIAL", "AUTH", "COOKIE"]
        var out: [String: String] = [:]
        for (k, v) in base {
            let upper = k.uppercased()
            if blockedTokens.contains(where: { upper.contains($0) }) {
                continue
            }
            out[k] = v
        }
        return out
    }
}
