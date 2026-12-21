import Foundation

/// Canonical OS-layer privacy & self-protection policy shared across ScreenCaptureKit,
/// AccessibilityReader, PerceptionEngine, VisionOCR, SafetyGate, and ActionJournal.
/// Inspired by Benson's Local Privacy Shield (MIT).
public enum PrivacyPolicy {
    /// Default bundle identifiers excluded from screen capture, AX reads, OCR, and agent interaction.
    public static let defaultExcludedBundleIDs: [String] = [
        "dev.glide.Glide",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "com.apple.Passwords",
        "com.apple.keychainaccess",
        "com.apple.SecurityAgent",
        "com.apple.LocalAuthentication.UIAgent",
        "com.dashlane.Dashlane",
        "org.keepassxc.keepassxc",
        "com.lastpass.LastPass",
        "me.proton.pass.electron",
        "com.nordpass.macos.NordPass",
        "in.sinew.Enpass-Desktop",
        "com.siber.RoboForm",
        "com.callpod.keeper.mac",
        "org.whispersystems.signal-desktop",
        "com.authy.mac",
        "io.ente.auth",
        "com.yubico.yubioath",
    ]

    /// System security dialogs and Glide itself (always hard-blocked regardless of user toggles).
    public static let systemSecurityOrSelfNames: Set<String> = [
        "glide",
        "glideapp",
        "dev.glide.glide",
        "keychain access",
        "securityagent",
        "com.apple.securityagent",
        "com.apple.keychainaccess",
        "com.apple.localauthentication.uiagent",
        "coreautha",
    ]

    /// Built-in password managers, 2FA authenticators, and private vault apps (name-based fallback).
    public static let builtInSensitiveAppNames: Set<String> = [
        "1password", "1password 7", "1password 8", "1password7", "1password8", "onepassword",
        "passwords", "icloud passwords", "keychain access",
        "bitwarden", "signal", "keepass", "keepassxc",
        "dashlane", "lastpass", "proton pass", "protonpass",
        "nordpass", "enpass", "roboform",
        "keeper", "keeper password manager",
        "authy", "ente auth", "yubico authenticator",
    ]

    /// Returns `true` if `appName` or `bundleID` refers to Glide itself or a macOS security/auth dialog.
    public static func isSystemSecurityOrSelf(appName: String = "", bundleID: String? = nil) -> Bool {
        let normName = normalize(appName)
        let normBundle = normalize(bundleID ?? "")
        if !normName.isEmpty && systemSecurityOrSelfNames.contains(normName) {
            return true
        }
        if !normBundle.isEmpty {
            if systemSecurityOrSelfNames.contains(normBundle) { return true }
            if normBundle == "dev.glide.glide" || normBundle.hasPrefix("dev.glide.") { return true }
            if normBundle.contains("securityagent") || normBundle.contains("localauthentication") { return true }
        }
        return false
    }

    /// Returns `true` if the app is a built-in password manager/authenticator or matches `excludedBundleIDs`.
    public static func isPrivacyProtected(
        appName: String = "",
        bundleID: String? = nil,
        excludedBundleIDs: [String] = defaultExcludedBundleIDs
    ) -> Bool {
        if isSystemSecurityOrSelf(appName: appName, bundleID: bundleID) {
            return true
        }
        let normName = normalize(appName)
        let compactName = normName.replacingOccurrences(of: " ", with: "")
        let normBundle = normalize(bundleID ?? "")

        if !normName.isEmpty && (builtInSensitiveAppNames.contains(normName) || builtInSensitiveAppNames.contains(compactName)) {
            return true
        }
        if !normBundle.isEmpty {
            for raw in excludedBundleIDs {
                let ex = normalize(raw)
                guard !ex.isEmpty else { continue }
                if normBundle == ex || normName == ex {
                    return true
                }
            }
            // Substring heuristics for password-manager bundle IDs even if renamed.
            let sensitiveBundleTokens = [
                "1password", "onepassword", "bitwarden", "keepass", "dashlane",
                "lastpass", "proton.pass", "nordpass", "enpass", "roboform",
                "com.apple.passwords", "keychainaccess", "authy", "ente.auth", "yubioath",
            ]
            if sensitiveBundleTokens.contains(where: { normBundle.contains($0) }) {
                return true
            }
        }
        return false
    }

    private static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
