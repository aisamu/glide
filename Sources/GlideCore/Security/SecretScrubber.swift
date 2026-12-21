import Foundation

public enum SecretScrubber {
    public static let marker = "[REDACTED]"
    private static let maxScanLength = 64 * 1024

    private struct Rule: @unchecked Sendable {
        let regex: NSRegularExpression
        let template: String

        init?(_ pattern: String, template: String = SecretScrubber.marker, options: NSRegularExpression.Options = []) {
            guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
            self.regex = re
            self.template = template
        }
    }

    private static let authSchemes = #"(?:Token|ApiKey|API-Key|OAuth|Digest|Negotiate|Hawk|Mutual|HOBA|MAC|HMAC|AWS4-HMAC-SHA256|SCRAM-SHA-[0-9]+)"#

    private static let rules: [Rule] = [
        // PEM and PGP private key blocks (terminated or unterminated).
        Rule(#"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY(?: BLOCK)?-----[\s\S]*?(?:-----END (?:[A-Z0-9]+ )*PRIVATE KEY(?: BLOCK)?-----|$)"#),
        // Authorization headers: Bearer / Basic / known auth schemes.
        Rule(#"\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]{6,}"#, template: "$1 \(marker)", options: .caseInsensitive),
        Rule(#"(authorization"?\s*[:=]\s*"?\#(authSchemes)\s+)[^\s"',;&}]{6,}"#, template: "$1\(marker)", options: .caseInsensitive),
        // Query parameters & signed URLs.
        Rule(#"([?&;#](?:key|api[_-]?key|apikey|access[_-]?token|refresh[_-]?token|id[_-]?token|token|secret|client[_-]?secret|password|passwd|pwd|sig|signature|x-amz-signature|x-amz-security-token|x-amz-credential|x-goog-signature|x-goog-credential)=)[^&\s"'<>#]+"#, template: "$1\(marker)", options: .caseInsensitive),
        // Labeled key/value pairs (JSON, headers, prose).
        Rule(#"(\b(?:x-goog-api-key|x-api-key|api[_-]?key|access[_-]?token|refresh[_-]?token|client[_-]?secret|secret[_-]?key|aws[_-]?secret[_-]?access[_-]?key|private[_-]?key|auth[_-]?token|password|passwd|passphrase)"?\s*[:=]\s*"?)(?!Bearer\b|Basic\b|\[REDACTED\])[^\s"',;&}]{4,}"#, template: "$1\(marker)", options: .caseInsensitive),
        // OpenAI, Anthropic, OpenRouter, DeepSeek.
        Rule(#"\bsk-(?:ant-|proj-|or-v1-|or-|svcacct-|admin-)?[A-Za-z0-9_\-]{12,}"#),
        // Stripe keys & webhook secrets, ElevenLabs.
        Rule(#"\b(?:sk|rk|pk)_(?:live|test)_[A-Za-z0-9]{10,}"#),
        Rule(#"\b(?:whsec|xi)_[A-Za-z0-9]{20,}"#),
        // GitHub tokens.
        Rule(#"\bgh[pousr]_[A-Za-z0-9]{24,}|\bgithub_pat_[A-Za-z0-9_]{20,}"#),
        // GitLab, npm, HuggingFace, Groq, xAI, Together, Vercel, PyPI.
        Rule(#"\bglpat-[A-Za-z0-9_\-]{20,}|\bnpm_[A-Za-z0-9]{30,}\b|\bhf_[A-Za-z0-9]{24,}|\bgsk_[A-Za-z0-9]{20,}|\bxai-[A-Za-z0-9]{20,}|\btgp_v1_[A-Za-z0-9_\-]{20,}|\bpypi-[A-Za-z0-9_\-]{20,}|\bvck_[A-Za-z0-9_\-]{20,}"#),
        // US Social Security Numbers.
        Rule(#"\b\d{3}-\d{2}-\d{4}\b"#),
        // AWS access key IDs.
        Rule(#"\b(?:AKIA|ASIA|ABIA|ACCA)[0-9A-Z]{16}\b"#),
        // Slack tokens & webhooks.
        Rule(#"\bxox[a-z]-[A-Za-z0-9\-]{8,}|\bxapp-[A-Za-z0-9\-]{8,}"#),
        Rule(#"\bhooks\.slack\.com/(?:services|workflows)/[A-Za-z0-9/_\-]+"#, template: "hooks.slack.com/\(marker)"),
        // Google API / OAuth tokens.
        Rule(#"\bAIza[0-9A-Za-z_\-]{20,}|\bya29\.[0-9A-Za-z_\-]{20,}|\bGOCSPX-[A-Za-z0-9_\-]{20,}"#),
        // Shopify, DigitalOcean, Telegram bot tokens.
        Rule(#"\bshp(?:at|ss|ca|pa)_[a-fA-F0-9]{32}\b|\bdo[por]_v1_[a-f0-9]{64}\b"#),
        Rule(#"\b\d{8,10}:AA[A-Za-z0-9_\-]{33}\b"#),
        // JWTs.
        Rule(#"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{4,}\.[A-Za-z0-9_\-]{4,}"#),
        // .env-style assignments (UPPER_CASE_SECRET=value). Anchored at identifier start with bounded length to avoid backtracking.
        Rule(#"((?<![A-Z0-9_])(?:[A-Z0-9]{1,30}_){0,6}(?:SECRET|TOKEN|PASSWORD|PASSWD|PASSPHRASE|APIKEY|API_KEY|PRIVATE_KEY|ACCESS_KEY|CREDENTIALS?)(?:_[A-Z0-9]{1,30}){0,4}["']?\s*[:=]\s*["']?)(?!\[REDACTED\])[^\s"']{4,}"#, template: "$1\(marker)"),
        // CLI flags (--password x, --token=x).
        Rule(#"((?<![\w\-])--?(?:password|passwd|pwd|pass|token|secret|api[_-]?key|access[_-]?token|auth[_-]?token)(?:=|\s+))(?!\[REDACTED\])[^\s'"]+"#, template: "$1\(marker)", options: .caseInsensitive),
    ].compactMap { $0 }

    private static let nonWhitespaceRegex = try? NSRegularExpression(pattern: #"\S+"#)
    private static let cardRegex = try? NSRegularExpression(pattern: #"(?<![\d\-])\d(?:[ \-]?\d){12,18}(?![\d\-])"#)
    private static let cardBrandRegex = try? NSRegularExpression(pattern: #"^(?:4|5[1-5]|2[2-7]|3[47]|35|30[0-5]|36|38|6(?:011|5|4[4-9]))"#)
    private static let cardGroupedRegex = try? NSRegularExpression(pattern: #"^(?:\d{4}(?:[ \-]\d{4})*(?:[ \-]\d{1,4})?|\d{4}[ \-]\d{6}[ \-]\d{4,5})$"#)

    private static let ibanRegex = try? NSRegularExpression(pattern: #"\b[A-Z]{2}\d{2}(?: ?[A-Z0-9]{4}){2,7}(?: ?[A-Z0-9]{1,4})?\b"#)
    private static let ibanLengths: [String: Int] = [
        "AD": 24, "AE": 23, "AL": 28, "AT": 20, "BE": 16, "BG": 22, "CH": 21, "CY": 28,
        "CZ": 24, "DE": 22, "DK": 18, "EE": 20, "ES": 24, "FI": 18, "FR": 27, "GB": 22,
        "GR": 27, "HR": 21, "HU": 28, "IE": 22, "IL": 23, "IS": 26, "IT": 27, "LI": 21,
        "LT": 20, "LU": 20, "LV": 21, "MC": 27, "MT": 31, "NL": 18, "NO": 15, "PL": 28,
        "PT": 25, "RO": 24, "RS": 22, "SA": 24, "SE": 24, "SI": 19, "SK": 24, "SM": 27,
        "TR": 26, "UA": 29,
    ]

    /// Zero-false-negative O(n) UTF-8 ASCII byte-signature prefilter (~50 ns) inspired by Benson's PrivacyRedactor.
    /// Returns `false` for normal UI strings that cannot match any secret rule, URL credential, Luhn card, or IBAN.
    public static func mightContainSecretFast(_ text: String) -> Bool {
        var copy = text
        copy.makeContiguousUTF8()
        return copy.utf8.withContiguousStorageIfAvailable { bytes -> Bool in
            let len = bytes.count
            guard len >= 8 else { return false }

            var digitCount = 0
            var hasDash = false
            var hasIBANPrefix = false

            @inline(__always)
            func matchASCII(_ offset: Int, _ lit: StaticString) -> Bool {
                let patLen = lit.utf8CodeUnitCount
                guard offset + patLen <= len else { return false }
                return lit.withUTF8Buffer { pat in
                    for j in 0..<patLen {
                        if bytes[offset + j] != pat[j] { return false }
                    }
                    return true
                }
            }

            @inline(__always)
            func matchCaseInsensitiveASCII(_ offset: Int, _ lowerLit: StaticString) -> Bool {
                let patLen = lowerLit.utf8CodeUnitCount
                guard offset + patLen <= len else { return false }
                return lowerLit.withUTF8Buffer { pat in
                    for j in 0..<patLen {
                        var b = bytes[offset + j]
                        if b >= 0x41 && b <= 0x5A { b &+= 32 }
                        if b != pat[j] { return false }
                    }
                    return true
                }
            }

            @inline(__always)
            func isWhitespace(_ b: UInt8) -> Bool {
                b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
            }

            var i = 0
            while i < len {
                let b = bytes[i]
                if b == 0x3A || b == 0x3D || b == 0x5F { // ':', '=', '_'
                    return true
                }
                if b >= 0x30 && b <= 0x39 { // '0'...'9'
                    digitCount += 1
                    if digitCount >= 13 { return true }
                } else if b == 0x2D { // '-'
                    hasDash = true
                    if matchASCII(i, "-----BEGIN ") { return true }
                    // CLI flags: `-password `, `--token `, etc.
                    if i + 2 < len {
                        let next = bytes[i + 1]
                        if next == 0x2D { // "--"
                            let c = bytes[i + 2] | 0x20
                            if c == 0x70 || c == 0x74 || c == 0x73 || c == 0x61 { return true }
                        } else {
                            let c = next | 0x20
                            if c == 0x70 || c == 0x74 || c == 0x73 || c == 0x61 { return true }
                        }
                    }
                } else if b >= 0x41 && b <= 0x5A { // 'A'...'Z'
                    if !hasIBANPrefix && len >= 15 && i + 3 < len {
                        let b1 = bytes[i + 1], b2 = bytes[i + 2], b3 = bytes[i + 3]
                        if b1 >= 0x41 && b1 <= 0x5A && b2 >= 0x30 && b2 <= 0x39 && b3 >= 0x30 && b3 <= 0x39 {
                            hasIBANPrefix = true
                        }
                    }
                    switch b {
                    case 0x41: // 'A'
                        if matchASCII(i, "AIza") || matchASCII(i, "AKIA") || matchASCII(i, "ASIA")
                            || matchASCII(i, "ABIA") || matchASCII(i, "ACCA") {
                            return true
                        }
                    case 0x42: // 'B' -> Bearer / Basic
                        if (matchCaseInsensitiveASCII(i, "bearer") && i + 6 < len && isWhitespace(bytes[i + 6]))
                            || (matchCaseInsensitiveASCII(i, "basic") && i + 5 < len && isWhitespace(bytes[i + 5])) {
                            return true
                        }
                    case 0x47: // 'G' -> GOCSPX-
                        if matchASCII(i, "GOCSPX-") { return true }
                    default:
                        break
                    }
                } else {
                    switch b {
                    case 0x62: // 'b' -> bearer / basic
                        if (matchCaseInsensitiveASCII(i, "bearer") && i + 6 < len && isWhitespace(bytes[i + 6]))
                            || (matchCaseInsensitiveASCII(i, "basic") && i + 5 < len && isWhitespace(bytes[i + 5])) {
                            return true
                        }
                    case 0x73: // 's' -> sk-
                        if matchASCII(i, "sk-") { return true }
                    case 0x67: // 'g' -> glpat-
                        if matchASCII(i, "glpat-") { return true }
                    case 0x78: // 'x' -> xai-, xox, xapp-
                        if matchASCII(i, "xai-") || matchASCII(i, "xox") || matchASCII(i, "xapp-") { return true }
                    case 0x70: // 'p' -> pypi-
                        if matchASCII(i, "pypi-") { return true }
                    case 0x65: // 'e' -> eyJ
                        if matchASCII(i, "eyJ") { return true }
                    case 0x79: // 'y' -> ya29.
                        if matchASCII(i, "ya29.") { return true }
                    case 0x68: // 'h' -> hooks.slack.com/
                        if matchASCII(i, "hooks.slack.com/") { return true }
                    default:
                        break
                    }
                }
                i += 1
            }

            if hasIBANPrefix { return true }
            if hasDash && digitCount >= 9 { return true }
            return false
        } ?? true
    }

    public static func scrub(_ input: String, extraSecrets: [String] = []) -> String {
        if extraSecrets.isEmpty && !mightContainSecretFast(input) {
            return input
        }
        let head: String
        let tail: String
        if input.count > maxScanLength {
            let idx = input.index(input.startIndex, offsetBy: maxScanLength)
            head = String(input[..<idx])
            tail = String(input[idx...])
        } else {
            head = input
            tail = ""
        }

        var out = head
        for secret in extraSecrets where secret.count >= 6 {
            out = out.replacingOccurrences(of: secret, with: marker)
        }
        out = scrubURLCredentials(out)
        for rule in rules {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = rule.regex.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: rule.template)
        }
        out = scrubCards(out)
        out = scrubIBANs(out)
        return out + tail
    }

    /// Returns true if `input` contains any secret pattern that `scrub` would mask.
    public static func containsSecret(_ input: String) -> Bool {
        guard mightContainSecretFast(input) else { return false }
        return scrub(input) != input
    }

    /// Returns true if `raw` or up to 3 iterative percent-decoded forms contain a detected secret.
    public static func containsSecretRawOrDecoded(_ raw: String) -> Bool {
        guard !raw.isEmpty else { return false }
        if containsSecret(raw) { return true }
        var current = raw
        for _ in 0..<3 {
            let decoded = current.removingPercentEncoding ?? lenientPercentDecode(current)
            guard decoded != current else { break }
            if containsSecret(decoded) { return true }
            current = decoded
        }
        return false
    }

    private static func lenientPercentDecode(_ raw: String) -> String {
        let bytes = Array(raw.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        func hexNibble(_ b: UInt8) -> UInt8? {
            switch b {
            case 0x30...0x39: return b - 0x30
            case 0x41...0x46: return b - 0x41 + 10
            case 0x61...0x66: return b - 0x61 + 10
            default: return nil
            }
        }
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x25, i + 2 < bytes.count,
               let hi = hexNibble(bytes[i + 1]), let lo = hexNibble(bytes[i + 2]) {
                out.append((hi << 4) | lo)
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Masks `scheme://user:pass@host` while preserving paths like `https://medium.com/@user`.
    private static func scrubURLCredentials(_ text: String) -> String {
        guard text.contains("://"), text.contains("@") else { return text }
        guard let tokenRe = nonWhitespaceRegex else { return text }
        let ns = text as NSString
        let matches = tokenRe.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var result = ""
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                result += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            }
            let tok = ns.substring(with: m.range)
            if let schemeRange = tok.range(of: "://"),
               let atIdx = tok.lastIndex(of: "@"),
               atIdx > schemeRange.upperBound {
                let auth = String(tok[schemeRange.upperBound..<atIdx])
                if let slashIdx = auth.firstIndex(of: "/") {
                    if auth[..<slashIdx].contains(":") {
                        result += String(tok[..<schemeRange.upperBound]) + marker + String(tok[atIdx...])
                    } else {
                        result += tok
                    }
                } else {
                    result += String(tok[..<schemeRange.upperBound]) + marker + String(tok[atIdx...])
                }
            } else {
                result += tok
            }
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            result += ns.substring(from: cursor)
        }
        return result
    }

    private static func scrubCards(_ text: String) -> String {
        guard let cardRegex, let cardBrandRegex, let cardGroupedRegex else { return text }
        return replaceMatches(in: text, regex: cardRegex) { candidate in
            let digits = candidate.filter(\.isNumber)
            guard (13...19).contains(digits.count) else { return candidate }
            if Set(digits).count <= 1 { return candidate }
            let dRange = NSRange(digits.startIndex..<digits.endIndex, in: digits)
            guard cardBrandRegex.firstMatch(in: digits, range: dRange) != nil else { return candidate }
            let seps = Set(candidate.filter { $0 == " " || $0 == "-" })
            if seps.count > 1 { return candidate }
            if seps.count == 1 {
                let cRange = NSRange(candidate.startIndex..<candidate.endIndex, in: candidate)
                guard cardGroupedRegex.firstMatch(in: candidate, range: cRange) != nil else { return candidate }
            }
            return isValidLuhn(digits) ? marker : candidate
        }
    }

    public static func isValidLuhn(_ digits: String) -> Bool {
        var sum = 0
        var alt = false
        for ch in digits.reversed() {
            guard var n = ch.wholeNumberValue else { return false }
            if alt {
                n *= 2
                if n > 9 { n -= 9 }
            }
            sum += n
            alt.toggle()
        }
        return sum % 10 == 0
    }

    private static func scrubIBANs(_ text: String) -> String {
        guard let ibanRegex else { return text }
        return replaceMatches(in: text, regex: ibanRegex) { candidate in
            let compact = candidate.filter { $0 != " " }
            let country = String(compact.prefix(2))
            let expected = ibanLengths[country]
            if let expected {
                guard compact.count >= expected else { return candidate }
            } else {
                guard (15...34).contains(compact.count) else { return candidate }
            }
            let checkStr: String
            if let expected, compact.count > expected {
                checkStr = String(compact.prefix(expected))
            } else {
                checkStr = compact
            }
            guard isValidIBAN(checkStr) else { return candidate }
            if let expected, compact.count > expected {
                var seen = 0
                var splitIdx = candidate.endIndex
                for idx in candidate.indices {
                    if candidate[idx] != " " {
                        seen += 1
                        if seen == expected {
                            splitIdx = candidate.index(after: idx)
                            break
                        }
                    }
                }
                return marker + String(candidate[splitIdx...])
            }
            return marker
        }
    }

    public static func isValidIBAN(_ compact: String) -> Bool {
        guard compact.count >= 15 else { return false }
        let rearranged = String(compact.dropFirst(4)) + String(compact.prefix(4))
        var rem = 0
        for scalar in rearranged.unicodeScalars {
            let v = scalar.value
            if v >= 48 && v <= 57 { // 0-9
                rem = (rem * 10 + Int(v - 48)) % 97
            } else if v >= 65 && v <= 90 { // A-Z -> 10..35
                let num = Int(v - 55)
                rem = (rem * 100 + num) % 97
            } else {
                return false
            }
        }
        return rem == 1
    }

    private static func replaceMatches(in text: String, regex: NSRegularExpression, transform: (String) -> String) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var out = ""
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            }
            let sub = ns.substring(with: m.range)
            out += transform(sub)
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            out += ns.substring(from: cursor)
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
