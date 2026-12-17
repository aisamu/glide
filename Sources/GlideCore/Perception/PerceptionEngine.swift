import AppKit
import CoreGraphics
import Foundation

public struct ScreenObservation: Sendable {
    public var snapshot: ScreenSnapshot
    public var jpegData: Data?
    public var usedROI: Bool
    public var unchanged: Bool
    public var durationMs: Double
}

/// Caches main display bounds without hopping to `MainActor` on every observation.
final class DisplayBoundsCache: @unchecked Sendable {
    static let shared = DisplayBoundsCache()
    private let lock = NSLock()
    private var cachedBounds = ScreenRect(x: 0, y: 0, width: 1440, height: 900)
    private var cachedScale = 2.0
    private var dirty = true

    private init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.invalidate()
        }
    }

    func current() async -> (ScreenRect, Double) {
        let fast: (ScreenRect, Double, Bool) = lock.withLock { (cachedBounds, cachedScale, dirty) }
        if !fast.2 { return (fast.0, fast.1) }
        let fresh = await MainActor.run { () -> (ScreenRect, Double) in
            let s = NSScreen.main ?? NSScreen.screens.first
            let f = s?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            return (ScreenRect(x: f.origin.x, y: f.origin.y, width: f.width, height: f.height), Double(s?.backingScaleFactor ?? 2.0))
        }
        lock.withLock {
            cachedBounds = fresh.0
            cachedScale = fresh.1
            dirty = false
        }
        return fresh
    }

    func invalidate() {
        lock.withLock { dirty = true }
    }
}

/// Coordinates AX tree reading, ScreenCaptureKit, Accelerate tile-diff, and Apple Vision OCR.
/// Maintains previous snapshot & tile hashes for delta prompts and stale-target verification.
public actor PerceptionEngine {
    private var previousSnapshot: ScreenSnapshot?
    private var previousFrame: CapturedFrame?
    private var previousHash: UInt64?
    private var previousTiles: [UInt64]?

    public init() {}

    public func reset() {
        previousSnapshot = nil
        previousFrame = nil
        previousHash = nil
        previousTiles = nil
    }

    public func lastSnapshot() -> ScreenSnapshot? { previousSnapshot }

    /// Tier 1 / Tier 3 / Tier 5 observation — only captures pixels or runs OCR when explicitly needed.
    public func observe(
        config: GlideConfig,
        includeOCR: Bool = false,
        includeImage: Bool = false,
        forceFullImage: Bool = false,
        annotateSoM: Bool = false
    ) async -> ScreenObservation {
        let start = CFAbsoluteTimeGetCurrent()
        let frontPid = AccessibilityReader.frontmostApp()?.processIdentifier ?? 0
        let ax: (app: String, bundleID: String?, pid: Int32, windowTitle: String, focusedIsSecure: Bool, elements: [ScreenElement])
        if frontPid > 0, let cached = AXLiveCache.shared.cachedTree(for: frontPid) {
            ax = (cached.appName, cached.bundleID, cached.pid, cached.windowTitle, cached.focusedIsSecure, cached.elements)
        } else {
            ax = AccessibilityReader.readFrontmost()
            if ax.pid > 0 {
                AXLiveCache.shared.store(AXLiveCache.CachedTree(
                    pid: ax.pid,
                    appName: ax.app,
                    bundleID: ax.bundleID,
                    windowTitle: ax.windowTitle,
                    focusedIsSecure: ax.focusedIsSecure,
                    elements: ax.elements,
                    timestamp: Date()
                ))
            }
        }
        let mainBounds = await DisplayBoundsCache.shared.current()

        var merged = ax.elements
        var usedOCR = false
        var frameHash: UInt64? = nil
        var changedRegions: [ScreenRect] = []
        var unchanged = false
        var jpegData: Data? = nil
        var usedROI = false
        var displayBounds = mainBounds.0
        var scaleFactor = mainBounds.1

        // Auto-enable OCR if the app returned suspiciously few AX elements (e.g. WebGL/game/canvas/unaccessible Electron).
        let needsPixels = includeOCR || includeImage || (ax.elements.count < 2 && CGPreflightScreenCaptureAccess())

        if needsPixels, let captured = try? await ScreenCapturer.captureActiveDisplay(excludedBundleIDs: config.excludedBundleIDs) {
            displayBounds = captured.displayBounds
            scaleFactor = captured.scaleFactor

            let diff = FrameDiffer.analyze(
                image: captured.image,
                previousHash: previousHash,
                previousTiles: previousTiles
            )
            frameHash = diff.dHash
            unchanged = diff.unchanged
            changedRegions = diff.changedNormalizedRects.map { r in
                ScreenRect(
                    x: displayBounds.x + r.x * displayBounds.width,
                    y: displayBounds.y + r.y * displayBounds.height,
                    width: r.width * displayBounds.width,
                    height: r.height * displayBounds.height
                )
            }

            if includeOCR || ax.elements.count < 4 {
                if let ocrEls = try? await VisionOCR.recognize(image: captured.image, displayBounds: displayBounds, fast: true) {
                    usedOCR = true
                    merged = deduplicateMerge(primary: merged, secondary: ocrEls)
                }
            }

            // Re-index elements deterministically top-to-bottom, left-to-right.
            merged = assignIndices(merged)

            if includeImage && (!unchanged || forceFullImage || previousFrame == nil) {
                let roi: ScreenRect?
                if !forceFullImage, let u = diff.unionNormalizedRect, (u.width * u.height) < 0.55 {
                    roi = u
                    usedROI = true
                } else {
                    roi = nil
                }
                let targetMaxW = usedROI ? min(512, config.maxImageWidth) : config.maxImageWidth
                if annotateSoM && roi == nil {
                    // Downscale BEFORE drawing Set-of-Mark badges to avoid allocating/compositing a full Retina copy.
                    let resized = ScreenCapturer.resize(image: captured.image, maxWidth: targetMaxW)
                    let annotated = ScreenCapturer.annotateSetOfMark(
                        image: resized,
                        elements: merged,
                        displayBounds: displayBounds
                    )
                    jpegData = try? ScreenCapturer.encodeJPEGRaw(image: annotated, quality: config.jpegQuality)
                } else {
                    var imgToEncode = captured.image
                    if annotateSoM {
                        imgToEncode = ScreenCapturer.annotateSetOfMark(
                            image: imgToEncode,
                            elements: merged,
                            displayBounds: displayBounds
                        )
                    }
                    jpegData = try? ScreenCapturer.encodeJPEG(
                        image: imgToEncode,
                        normalizedROI: roi,
                        maxWidth: targetMaxW,
                        quality: config.jpegQuality
                    )
                }
            }

            previousFrame = captured
            previousHash = diff.dHash
            previousTiles = diff.tileHashes
        } else {
            merged = assignIndices(merged)
        }

        let snap = ScreenSnapshot(
            timestamp: Date(),
            appName: ax.app,
            bundleIdentifier: ax.bundleID,
            pid: ax.pid,
            windowTitle: ax.windowTitle,
            displayBounds: displayBounds,
            scaleFactor: scaleFactor,
            elements: merged,
            frameHash: frameHash,
            changedRegions: changedRegions,
            usedOCR: usedOCR,
            isPractice: false,
            focusedIsSecure: ax.focusedIsSecure
        )
        previousSnapshot = snap
        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        return ScreenObservation(snapshot: snap, jpegData: jpegData, usedROI: usedROI, unchanged: unchanged, durationMs: elapsed)
    }

    /// Re-verifies that the target screen region hasn't changed since the snapshot was captured (stale-target guard).
    public func isTargetStale(pointX: Double, pointY: Double, config: GlideConfig) async -> Bool {
        guard let prev = previousFrame, let prevTiles = previousTiles,
              let fresh = try? await ScreenCapturer.captureActiveDisplay(excludedBundleIDs: config.excludedBundleIDs) else {
            return false
        }
        let diff = FrameDiffer.analyze(image: fresh.image, previousHash: previousHash, previousTiles: prevTiles)
        let nx = (pointX - prev.displayBounds.x) / max(1, prev.displayBounds.width)
        let ny = (pointY - prev.displayBounds.y) / max(1, prev.displayBounds.height)
        return FrameDiffer.regionChanged(normalizedX: nx, normalizedY: ny, beforeTiles: prevTiles, afterTiles: diff.tileHashes)
    }

    private func deduplicateMerge(primary: [ScreenElement], secondary: [ScreenElement]) -> [ScreenElement] {
        var out = primary
        let normalizedPrimary = primary.map { ($0.frame.midX, $0.frame.midY, AccessibilityReader.normalizeLabel($0.label)) }
        for ocr in secondary {
            let normOcr = AccessibilityReader.normalizeLabel(ocr.label)
            guard !normOcr.isEmpty else { continue }
            let ox = ocr.frame.midX
            let oy = ocr.frame.midY
            let duplicate = normalizedPrimary.contains { (px, py, normAx) in
                guard abs(px - ox) < 30 && abs(py - oy) < 16 else { return false }
                return normAx.contains(normOcr) || normOcr.contains(normAx)
            }
            if !duplicate {
                out.append(ocr)
            }
        }
        return out
    }

    private func assignIndices(_ elements: [ScreenElement]) -> [ScreenElement] {
        var sorted = elements.sorted { a, b in
            if abs(a.frame.y - b.frame.y) > 10 { return a.frame.y < b.frame.y }
            return a.frame.x < b.frame.x
        }
        for i in sorted.indices {
            sorted[i].index = i + 1
        }
        return sorted
    }
}
