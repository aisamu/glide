import Darwin
import Foundation
import Security

/// Per-daemon random trusted-UI key (`ui.key`, mode 0600, 64 lowercase hex chars).
/// Only local UI processes running as the user (overlay, Raycast, CLI) can read it and call `approve`.
public enum UIKeyManager {
    public static let keyLength = 64

    public static func keyPath(forSocket socketPath: String) -> String {
        let dir = (socketPath as NSString).deletingLastPathComponent
        return (dir as NSString).appendingPathComponent("ui.key")
    }

    public static func generateKey() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            for i in 0..<bytes.count { bytes[i] = UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func writeKey(_ key: String, to path: String) throws {
        let url = URL(fileURLWithPath: path)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        try Data((key + "\n").utf8).write(to: url, options: .atomic)
        chmod(path, 0o600)
    }

    public static func readKey(at path: String) -> String? {
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == keyLength, trimmed.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }) else {
            return nil
        }
        return trimmed
    }

    public static func removeKey(at path: String) {
        unlink(path)
    }

    public static func verify(_ candidate: String?, against expected: String?) -> Bool {
        guard let candidate, let expected,
              candidate.count == keyLength, expected.count == keyLength else {
            return false
        }
        return RemoteAuth.constantTimeEquals(candidate, expected)
    }
}
