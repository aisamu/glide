import AppKit
import ApplicationServices
import Foundation

/// Instant macOS Accessibility window manager (halves, quarters, thirds, center, maximize, next display).
public enum WindowManager {
    public static func tile(appName: String?, layout: WindowTile) -> (ok: Bool, message: String) {
        let app: NSRunningApplication?
        if let name = appName, !name.isEmpty {
            let lower = name.lowercased()
            let compact = lower.replacingOccurrences(of: " ", with: "")
            app = NSWorkspace.shared.runningApplications.first {
                let n = $0.localizedName?.lowercased() ?? ""
                return n == lower || n.replacingOccurrences(of: " ", with: "") == compact || n.contains(lower)
            }
        } else {
            app = NSWorkspace.shared.frontmostApplication
        }

        guard let targetApp = app else {
            return (false, "App '\(appName ?? "frontmost")' not found.")
        }

        let appEl = AXUIElementCreateApplication(targetApp.processIdentifier)
        guard let win = AccessibilityReader.copyElement(appEl, attr: kAXFocusedWindowAttribute as CFString)
            ?? AccessibilityReader.copyElement(appEl, attr: kAXMainWindowAttribute as CFString) else {
            return (false, "No resizable window found for \(targetApp.localizedName ?? "app").")
        }

        let screens = NSScreen.screens
        guard let mainScreen = screens.first else {
            return (false, "No display available.")
        }
        let mainHeight = mainScreen.frame.height
        let currentFrame = AccessibilityReader.copyFrame(win) ?? ScreenRect(x: 0, y: 0, width: 800, height: 600)

        var targetScreen = screens.first { s in
            let f = toAXFrame(s.frame, mainHeight: mainHeight)
            return f.contains(x: currentFrame.midX, y: currentFrame.midY)
        } ?? mainScreen

        if layout == .nextDisplay, screens.count > 1,
           let idx = screens.firstIndex(where: { $0 == targetScreen }) {
            targetScreen = screens[(idx + 1) % screens.count]
        }

        let vis = toAXFrame(targetScreen.visibleFrame, mainHeight: mainHeight)
        let dest = computeFrame(visible: vis, layout: layout, current: currentFrame)

        var pos = CGPoint(x: dest.x, y: dest.y)
        var size = CGSize(width: dest.width, height: dest.height)
        guard let posVal = AXValueCreate(.cgPoint, &pos),
              let sizeVal = AXValueCreate(.cgSize, &size) else {
            return (false, "Failed to encode AX frame.")
        }

        // Apply size -> position -> size so apps moving between differently sized displays clamp cleanly.
        _ = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeVal)
        let pErr = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal)
        let sErr = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeVal)

        if pErr == .success || sErr == .success {
            return (true, "Tiled \(targetApp.localizedName ?? "window") to \(layout.rawValue).")
        }
        return (false, "Could not resize \(targetApp.localizedName ?? "window") (check Accessibility permission).")
    }

    public static func computeFrame(visible v: ScreenRect, layout: WindowTile, current: ScreenRect) -> ScreenRect {
        switch layout {
        case .left:
            return ScreenRect(x: v.x, y: v.y, width: v.width / 2, height: v.height)
        case .right:
            return ScreenRect(x: v.x + v.width / 2, y: v.y, width: v.width / 2, height: v.height)
        case .top:
            return ScreenRect(x: v.x, y: v.y, width: v.width, height: v.height / 2)
        case .bottom:
            return ScreenRect(x: v.x, y: v.y + v.height / 2, width: v.width, height: v.height / 2)
        case .topLeft:
            return ScreenRect(x: v.x, y: v.y, width: v.width / 2, height: v.height / 2)
        case .topRight:
            return ScreenRect(x: v.x + v.width / 2, y: v.y, width: v.width / 2, height: v.height / 2)
        case .bottomLeft:
            return ScreenRect(x: v.x, y: v.y + v.height / 2, width: v.width / 2, height: v.height / 2)
        case .bottomRight:
            return ScreenRect(x: v.x + v.width / 2, y: v.y + v.height / 2, width: v.width / 2, height: v.height / 2)
        case .leftThird:
            return ScreenRect(x: v.x, y: v.y, width: v.width / 3, height: v.height)
        case .centerThird:
            return ScreenRect(x: v.x + v.width / 3, y: v.y, width: v.width / 3, height: v.height)
        case .rightThird:
            return ScreenRect(x: v.x + v.width * 2 / 3, y: v.y, width: v.width / 3, height: v.height)
        case .leftTwoThirds:
            return ScreenRect(x: v.x, y: v.y, width: v.width * 2 / 3, height: v.height)
        case .rightTwoThirds:
            return ScreenRect(x: v.x + v.width / 3, y: v.y, width: v.width * 2 / 3, height: v.height)
        case .center:
            let w = min(current.width, v.width * 0.85)
            let h = min(current.height, v.height * 0.85)
            return ScreenRect(x: v.x + (v.width - w) / 2, y: v.y + (v.height - h) / 2, width: w, height: h)
        case .maximize:
            return v
        case .almostMaximize:
            let padX = v.width * 0.05
            let padY = v.height * 0.05
            return ScreenRect(x: v.x + padX, y: v.y + padY, width: v.width - padX * 2, height: v.height - padY * 2)
        case .nextDisplay:
            let w = min(current.width, v.width)
            let h = min(current.height, v.height)
            return ScreenRect(x: v.x + (v.width - w) / 2, y: v.y + (v.height - h) / 2, width: w, height: h)
        }
    }

    private static func toAXFrame(_ r: CGRect, mainHeight: CGFloat) -> ScreenRect {
        ScreenRect(x: r.origin.x, y: mainHeight - r.origin.y - r.height, width: r.width, height: r.height)
    }
}
