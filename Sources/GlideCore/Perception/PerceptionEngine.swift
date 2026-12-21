import AppKit
import CoreGraphics
import Foundation
@preconcurrency import Vision

public struct ScreenObservation: Sendable {
    public var snapshot: ScreenSnapshot
    public var jpegData: Data?
    public var usedROI: Bool
    public var unchanged: Bool
    public var durationMs: Double
    public var redactedRegions: Int

    public init(
        snapshot: ScreenSnapshot,
        jpegData: Data? = nil,
        usedROI: Bool = false,
        unchanged: Bool = false,
        durationMs: Double = 0,
        redactedRegions: Int = 0
    ) {
        self.snapshot = snapshot
        self.jpegData = jpegData
        self.usedROI = usedROI
        self.unchanged = unchanged
        self.durationMs = durationMs
        self.redactedRegions = redactedRegions
    }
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
    private var cachedObservations: [VNRecognizedTextObservation] = []
    private var cachedObservationsBounds: ScreenRect?
    private var cachedObservationsTimestamp: Date = .distantPast

    public init() {}

    public func reset() {
        previousSnapshot = nil
        previousFrame = nil
        previousHash = nil
        previousTiles = nil
        cachedObservations = []
        cachedObservationsBounds = nil
        cachedObservationsTimestamp = .distantPast
    }

    public func lastSnapshot() -> ScreenSnapshot? { previousSnapshot }

    /// Finds exact substring bounding box on screen using cached Vision OCR observations (<0.5 ms when fresh)
    /// or a fresh single-pass capture + ANE Vision OCR. Skips privacy-protected frontmost apps and secret lines.
    public func findOCRText(
        _ query: String,
        config: GlideConfig,
        nearPoint: CGPoint? = nil,
        maxCacheAge: TimeInterval = 1.0
    ) async -> OCRHit? {
        if let front = AccessibilityReader.frontmostApp(),
           PrivacyPolicy.isPrivacyProtected(
               appName: front.localizedName ?? "",
               bundleID: front.bundleIdentifier,
               excludedBundleIDs: config.excludedBundleIDs
           ) {
            return nil
        }
        if !cachedObservations.isEmpty,
           let bounds = cachedObservationsBounds,
           Date().timeIntervalSince(cachedObservationsTimestamp) <= maxCacheAge {
            if let hit = VisionOCR.searchObservations(
                cachedObservations,
                query: query,
                displayBounds: bounds,
                privacyShieldEnabled: true,
                nearPoint: nearPoint
            ) {
                return hit
            }
        }
        guard let captured = try? await ScreenCapturer.captureActiveDisplay(excludedBundleIDs: config.excludedBundleIDs),
              let batch = try? await VisionOCR.recognizeObservationBatch(image: captured.image, fast: true) else {
            return nil
        }
        let obs = batch.observations
        cachedObservations = obs
        cachedObservationsBounds = captured.displayBounds
        cachedObservationsTimestamp = Date()
        return VisionOCR.searchObservations(
            obs,
            query: query,
            displayBounds: captured.displayBounds,
            privacyShieldEnabled: true,
            nearPoint: nearPoint
        )
    }

    /// Tier 1 / Tier 3 / Tier 5 observation — only captures pixels or runs OCR when explicitly needed.
    /// Enforces Local Privacy Shield across AX, Vision OCR, and pixel redaction before JPEG encoding.
    public func observe(
        config: GlideConfig,
        includeOCR: Bool = false,
        includeImage: Bool = false,
        forceFullImage: Bool = false,
        annotateSoM: Bool = false
    ) async -> ScreenObservation {
        let start = CFAbsoluteTimeGetCurrent()
        let frontApp = AccessibilityReader.frontmostApp()
        let frontPid = frontApp?.processIdentifier ?? 0
        let frontName = frontApp?.localizedName ?? "Unknown"
        let frontBundle = frontApp?.bundleIdentifier
        let frontIsProtected = PrivacyPolicy.isPrivacyProtected(
            appName: frontName,
            bundleID: frontBundle,
            excludedBundleIDs: config.excludedBundleIDs
        )

        let ax: (app: String, bundleID: String?, pid: Int32, windowTitle: String, focusedIsSecure: Bool, elements: [ScreenElement])
        if frontIsProtected {
            ax = (frontName, frontBundle, frontPid, "", true, [])
        } else if frontPid > 0, let cached = AXLiveCache.shared.cachedTree(for: frontPid) {
            ax = (cached.appName, cached.bundleID, cached.pid, cached.windowTitle, cached.focusedIsSecure, cached.elements)
        } else {
            ax = AccessibilityReader.readFrontmost(excludedBundleIDs: config.excludedBundleIDs)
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
        var redactedRegions = 0
        var displayBounds = mainBounds.0
        var scaleFactor = mainBounds.1

        // Auto-enable OCR if the app returned suspiciously few AX elements (e.g. WebGL/game/canvas/unaccessible Electron).
        // Never capture OCR or pixels when a privacy-protected app (password manager / SecurityAgent / Glide) is frontmost.
        let needsPixels = !frontIsProtected && (includeOCR || includeImage || (ax.elements.count < 2 && CGPreflightScreenCaptureAccess()))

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

            let wantOCR = includeOCR || ax.elements.count < 4
            let wantImage = includeImage && (!unchanged || forceFullImage || previousFrame == nil)

            // Single-pass Vision OCR shared between element extraction and pixel secret redaction.
            var frameObservations: [VNRecognizedTextObservation]? = nil
            if wantOCR || wantImage {
                if let batch = try? await VisionOCR.recognizeObservationBatch(image: captured.image, fast: true) {
                    let obs = batch.observations
                    frameObservations = obs
                    cachedObservations = obs
                    cachedObservationsBounds = displayBounds
                    cachedObservationsTimestamp = Date()
                    if wantOCR {
                        usedOCR = true
                        let ocrEls = VisionOCR.elements(from: obs, displayBounds: displayBounds, privacyShieldEnabled: true)
                        merged = deduplicateMerge(primary: merged, secondary: ocrEls)
                    }
                }
            }

            // Re-index elements deterministically top-to-bottom, left-to-right.
            merged = assignIndices(merged)

            if wantImage {
                // Redact AXSecureTextField frames + Vision-OCR secret lines directly in pixels BEFORE SoM / JPEG encoding.
                let secureRects = merged.filter(\.isSecure).map(\.frame)
                let blockedPixelRects = PixelRedactor.pixelRects(
                    forLogicalRects: secureRects,
                    displayBounds: displayBounds,
                    imageWidth: captured.image.width,
                    imageHeight: captured.image.height
                )
                let redaction = PixelRedactor.redactImageWithObservations(
                    captured.image,
                    extraBlockedRects: blockedPixelRects,
                    existingObservations: frameObservations
                )
                let safeImage = redaction.image
                redactedRegions = redaction.redactedCount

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
                    let resized = ScreenCapturer.resize(image: safeImage, maxWidth: targetMaxW)
                    let annotated = ScreenCapturer.annotateSetOfMark(
                        image: resized,
                        elements: merged,
                        displayBounds: displayBounds
                    )
                    jpegData = try? ScreenCapturer.encodeJPEGRaw(image: annotated, quality: config.jpegQuality)
                } else {
                    var imgToEncode = safeImage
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
        return ScreenObservation(
            snapshot: snap,
            jpegData: jpegData,
            usedROI: usedROI,
            unchanged: unchanged,
            durationMs: elapsed,
            redactedRegions: redactedRegions
        )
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
