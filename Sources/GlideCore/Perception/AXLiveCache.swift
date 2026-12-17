import AppKit
import ApplicationServices
import Foundation
import os

/// Push-based macOS Accessibility cache backed by `AXObserver` and `NSWorkspace` activation notifications.
/// Keeps the active window's AX tree hot in memory (~0.1 ms lookup vs ~45 ms cold walk) and caches
/// each app's flattened `AXMenuBar` items across requests, invalidating immediately on UI change events.
public final class AXLiveCache: @unchecked Sendable {
    public struct CachedTree: Sendable {
        public var pid: Int32
        public var appName: String
        public var bundleID: String?
        public var windowTitle: String
        public var focusedIsSecure: Bool
        public var elements: [ScreenElement]
        public var timestamp: Date
    }

    private struct State {
        var tree: CachedTree?
        var dirty = true
        var observedPid: Int32 = 0
        var menuTitles: [Int32: [String]] = [:]
    }

    public static let shared = AXLiveCache()

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let mainLock = NSLock()
    private var observer: AXObserver?
    private var activationToken: NSObjectProtocol?
    private let maxAge: TimeInterval = 1.5

    private static let watchedNotifications: [String] = [
        kAXFocusedUIElementChangedNotification as String,
        kAXFocusedWindowChangedNotification as String,
        kAXMainWindowChangedNotification as String,
        kAXWindowCreatedNotification as String,
        kAXUIElementDestroyedNotification as String,
        kAXTitleChangedNotification as String,
        kAXLayoutChangedNotification as String,
    ]

    private static let debouncedNotifications: Set<String> = [
        kAXTitleChangedNotification as String,
        kAXLayoutChangedNotification as String,
    ]

    private var debounceWorkItem: DispatchWorkItem?

    /// Starts watching frontmost app switches (safe to call once at daemon/app startup).
    @MainActor
    public func startObserving() {
        guard activationToken == nil else { return }
        activationToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.invalidate()
            if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
                self?.attachObserver(pid: pid)
            }
        }
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            attachObserver(pid: pid)
        }
    }

    public init() {}

    public func invalidate() {
        lock.withLock { st in
            st.dirty = true
            st.tree = nil
        }
    }

    /// Returns a fresh cached AX tree if `pid` matches, no `AXObserver` invalidation fired, and age <= 1.5s.
    public func cachedTree(for pid: Int32) -> CachedTree? {
        lock.withLock { st in
            guard !st.dirty, let tree = st.tree, tree.pid == pid else { return nil }
            guard Date().timeIntervalSince(tree.timestamp) <= maxAge else { return nil }
            return tree
        }
    }

    public func store(_ tree: CachedTree) {
        lock.withLock { st in
            st.tree = tree
            st.dirty = false
        }
        let pid = tree.pid
        let needsAttach = lock.withLock { $0.observedPid != pid }
        if needsAttach {
            DispatchQueue.main.async { [weak self] in
                self?.attachObserver(pid: pid)
            }
        }
    }

    /// Speculatively warms the frontmost app's AX tree on a background thread (e.g. while user is still speaking).
    public func warmFrontmost() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard AXIsProcessTrusted() else { return }
            let ax = AccessibilityReader.readFrontmost()
            guard ax.pid > 0 else { return }
            let tree = CachedTree(
                pid: ax.pid,
                appName: ax.app,
                bundleID: ax.bundleID,
                windowTitle: ax.windowTitle,
                focusedIsSecure: ax.focusedIsSecure,
                elements: ax.elements,
                timestamp: Date()
            )
            self?.store(tree)
        }
    }

    public func invalidateDebounced(delay: TimeInterval = 0.1) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.debounceWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.invalidate()
            }
            self.debounceWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    public func hasCachedMenuTitles(pid: Int32) -> Bool {
        lock.withLock { $0.menuTitles[pid] != nil }
    }

    public func cachedMenuMatch(pid: Int32, query: String) -> Bool {
        let q = AccessibilityReader.normalizeLabel(query)
        guard !q.isEmpty else { return false }
        let titles = lock.withLock { $0.menuTitles[pid] }
        if let titles {
            return titles.contains { $0 == q || $0.hasPrefix(q) || $0.contains(q) }
        }
        return false
    }

    public func cacheMenuTitles(pid: Int32, titles: [String]) {
        lock.withLock { st in
            if st.menuTitles.count > 24 {
                st.menuTitles.removeAll(keepingCapacity: true)
            }
            st.menuTitles[pid] = titles
        }
    }

    private func attachObserver(pid: Int32) {
        guard AXIsProcessTrusted(), pid > 0 else { return }
        mainLock.lock()
        defer { mainLock.unlock() }

        let currentPid = lock.withLock { $0.observedPid }
        if currentPid == pid, observer != nil { return }

        if let old = observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(old), .defaultMode)
            observer = nil
        }

        var newObs: AXObserver?
        guard AXObserverCreate(pid, glideAXObserverCallback, &newObs) == .success, let obs = newObs else { return }
        let appEl = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for notif in Self.watchedNotifications {
            AXObserverAddNotification(obs, appEl, notif as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs
        lock.withLock { $0.observedPid = pid }
    }

    fileprivate func handleObserverNotification(_ notification: CFString) {
        let name = notification as String
        if Self.debouncedNotifications.contains(name) {
            invalidateDebounced()
        } else {
            invalidate()
        }
    }
}

private func glideAXObserverCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let cache = Unmanaged<AXLiveCache>.fromOpaque(refcon).takeUnretainedValue()
    cache.handleObserverNotification(notification)
}
