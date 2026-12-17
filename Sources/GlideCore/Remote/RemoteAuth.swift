import Foundation
import Security

/// Authentication, strict bind-address validation, and short-token Keychain storage for Glide Remote.
public enum RemoteAuth {
    public static let pairingTokenAccount = "remote.pairing.token"
    private static let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789") // 32 unambiguous chars (5 bits each)

    /// Only loopback (for `tailscale serve`) or strict Tailscale CGNAT (`100.64.0.0/10`) / ULA (`fd7a:115c:a1e0::/48`)
    /// addresses are permitted. Wildcard (`0.0.0.0`, `::`), LAN, and public IPs are always rejected.
    public static func isAllowedBindHost(_ raw: String) -> Bool {
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host == "127.0.0.1" || host == "localhost" || host == "::1" {
            return true
        }
        // Strict IPv4 Tailscale CGNAT: 100.64.0.0/10 (100.64.0.0 – 100.127.255.255)
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4,
           let a = UInt8(parts[0]),
           let b = UInt8(parts[1]),
           UInt8(parts[2]) != nil,
           UInt8(parts[3]) != nil {
            return a == 100 && (64...127).contains(b)
        }
        // Strict IPv6 Tailscale ULA: fd7a:115c:a1e0::/48
        if host.hasPrefix("fd7a:115c:a1e0:") && host.allSatisfy({ $0.isHexDigit || $0 == ":" }) && host.contains(":") {
            return true
        }
        return false
    }

    /// Generates a 60-bit cryptographically random, easy-to-type pairing code (`XXXX-XXXX-XXXX`).
    public static func generatePairingToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 12)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for i in 0..<bytes.count { bytes[i] = UInt8.random(in: 0...255) }
        }
        let chars = bytes.map { alphabet[Int($0 & 0x1F)] }
        return "\(String(chars[0..<4]))-\(String(chars[4..<8]))-\(String(chars[8..<12]))"
    }

    public static func currentToken() -> String? {
        guard let t = KeychainStore.load(account: pairingTokenAccount), !t.isEmpty else { return nil }
        return t
    }

    @discardableResult
    public static func getOrCreateToken() -> String {
        if let existing = currentToken() { return existing }
        let fresh = generatePairingToken()
        _ = KeychainStore.save(key: fresh, account: pairingTokenAccount)
        return fresh
    }

    @discardableResult
    public static func rotateToken() -> String {
        let fresh = generatePairingToken()
        _ = KeychainStore.save(key: fresh, account: pairingTokenAccount)
        return fresh
    }

    public static func normalized(_ token: String) -> String {
        token.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    /// Constant-time UTF-8 string comparison to avoid timing leaks on pairing token / session cookie checks.
    public static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        let maxLen = max(a.count, b.count)
        var diff: UInt8 = a.count == b.count ? 0 : 1
        for i in 0..<maxLen {
            let ca: UInt8 = i < a.count ? a[i] : 0
            let cb: UInt8 = i < b.count ? b[i] : 0
            diff |= (ca ^ cb)
        }
        return diff == 0 && !a.isEmpty
    }

    public static func generateSessionID() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

public struct RemoteIdentity: Sendable, Equatable {
    public var tailscaleLogin: String?
    public var tailscaleName: String?
    public var peerDescription: String

    public init(tailscaleLogin: String? = nil, tailscaleName: String? = nil, peerDescription: String = "local") {
        self.tailscaleLogin = tailscaleLogin
        self.tailscaleName = tailscaleName
        self.peerDescription = peerDescription
    }
}

public enum RemoteAuthResult: Sendable, Equatable {
    case authorized(RemoteIdentity)
    case unauthorized(String)
    case rateLimited(retryAfterSeconds: Int)
}

/// Manages active short-lived PWA session cookies and per-peer brute-force rate limiting.
public actor RemoteSessionStore {
    private struct Session {
        var id: String
        var identity: RemoteIdentity
        var expiresAt: Date
    }

    private struct FailureBucket {
        var count: Int
        var lockedUntil: Date?
    }

    private var sessions: [String: Session] = [:]
    private var failures: [String: FailureBucket] = [:]
    private let sessionTTL: TimeInterval
    private let maxFailures: Int
    private let lockoutSeconds: TimeInterval

    public init(sessionTTL: TimeInterval = 12 * 3600, maxFailures: Int = 5, lockoutSeconds: TimeInterval = 30) {
        self.sessionTTL = sessionTTL
        self.maxFailures = maxFailures
        self.lockoutSeconds = lockoutSeconds
    }

    public func revokeAll() {
        sessions.removeAll()
        failures.removeAll()
    }

    public func isAllowedUser(login: String?, allowlist: [String]) -> Bool {
        let cleaned = allowlist.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return true }
        guard let login = login?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !login.isEmpty else {
            return false
        }
        return cleaned.contains(login)
    }

    public func validateSession(cookieHeader: String?, identity: RemoteIdentity, allowlist: [String]) -> RemoteIdentity? {
        guard isAllowedUser(login: identity.tailscaleLogin, allowlist: allowlist) else { return nil }
        guard let sid = Self.extractCookie(named: "glide_sid", from: cookieHeader), !sid.isEmpty else { return nil }
        pruneExpired()
        guard let match = sessions.values.first(where: { RemoteAuth.constantTimeEquals($0.id, sid) }) else {
            return nil
        }
        if let expectedLogin = match.identity.tailscaleLogin, let actualLogin = identity.tailscaleLogin,
           expectedLogin.lowercased() != actualLogin.lowercased() {
            return nil
        }
        return identity.tailscaleLogin != nil ? identity : match.identity
    }

    public func authenticate(
        presentedToken: String?,
        expectedToken: String,
        identity: RemoteIdentity,
        allowlist: [String],
        peerKey: String
    ) -> RemoteAuthResult {
        guard isAllowedUser(login: identity.tailscaleLogin, allowlist: allowlist) else {
            return .unauthorized("Tailscale account is not in remoteAllowedUsers.")
        }
        let now = Date()
        if let bucket = failures[peerKey], let until = bucket.lockedUntil, until > now {
            return .rateLimited(retryAfterSeconds: max(1, Int(ceil(until.timeIntervalSince(now)))))
        }
        guard let raw = presentedToken, !raw.isEmpty else {
            return .unauthorized("Pairing token required.")
        }
        let ok = RemoteAuth.constantTimeEquals(RemoteAuth.normalized(raw), RemoteAuth.normalized(expectedToken))
        if ok {
            failures.removeValue(forKey: peerKey)
            return .authorized(identity)
        }
        var bucket = failures[peerKey] ?? FailureBucket(count: 0, lockedUntil: nil)
        bucket.count += 1
        if bucket.count >= maxFailures {
            bucket.lockedUntil = now.addingTimeInterval(lockoutSeconds)
            bucket.count = 0
        }
        failures[peerKey] = bucket
        return .unauthorized("Invalid pairing token.")
    }

    public func issueSession(for identity: RemoteIdentity) -> String {
        pruneExpired()
        let sid = RemoteAuth.generateSessionID()
        sessions[sid] = Session(id: sid, identity: identity, expiresAt: Date().addingTimeInterval(sessionTTL))
        return sid
    }

    private func pruneExpired() {
        let now = Date()
        sessions = sessions.filter { $0.value.expiresAt > now }
    }

    public static func extractCookie(named name: String, from header: String?) -> String? {
        guard let header, !header.isEmpty else { return nil }
        for part in header.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("\(name)=") {
                return String(trimmed.dropFirst(name.count + 1))
            }
        }
        return nil
    }
}
