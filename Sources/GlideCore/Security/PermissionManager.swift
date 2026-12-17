import AVFoundation
import ApplicationServices
import CoreGraphics
import Foundation
import Speech

public struct PermissionStatus: Codable, Sendable {
    public var accessibility: Bool
    public var screenRecording: Bool
    public var microphone: Bool
    public var speechRecognition: Bool
    public var inputMonitoring: Bool

    public var allCoreGranted: Bool { accessibility && screenRecording }
}

public enum PermissionManager {
    public static func check(promptAccessibility: Bool = false) -> PermissionStatus {
        let ax: Bool
        if promptAccessibility {
            let key = "AXTrustedCheckOptionPrompt" as CFString
            let opts = [key: kCFBooleanTrue!] as CFDictionary
            ax = AXIsProcessTrustedWithOptions(opts)
        } else {
            ax = AXIsProcessTrusted()
        }

        let screen = CGPreflightScreenCaptureAccess()
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let speech = SFSpeechRecognizer.authorizationStatus() == .authorized
        let input = CGPreflightListenEventAccess()

        return PermissionStatus(
            accessibility: ax,
            screenRecording: screen,
            microphone: mic,
            speechRecognition: speech,
            inputMonitoring: input
        )
    }

    public static func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
    }

    public static func requestInputMonitoring() {
        _ = CGRequestListenEventAccess()
    }

    public static let settingsURLs: [String: String] = [
        "accessibility": "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
        "screenRecording": "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
        "microphone": "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone",
        "speechRecognition": "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition",
        "inputMonitoring": "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent",
    ]
}
