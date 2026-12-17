import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ImageIO
import os
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

public struct CapturedFrame: Sendable {
    public var image: CGImage
    public var displayBounds: ScreenRect
    public var scaleFactor: Double
    public var timestamp: Date
}

public struct PixelBufferBox: @unchecked Sendable {
    public let buffer: CVPixelBuffer
    public let pts: CMTime
    public init(_ buffer: CVPixelBuffer, pts: CMTime) {
        self.buffer = buffer
        self.pts = pts
    }
}

public typealias ScreenFrameSubscriber = @Sendable (CapturedFrame, PixelBufferBox) -> Void

/// Persistent idle `SCStream` holder backed by zero-copy `CVPixelBuffer`/`IOSurface`.
/// Returns the latest frame in <1 ms instead of tearing up/down `SCScreenshotManager.captureImage` (~40-60 ms).
/// Auto-stops after 60 idle seconds when no remote mirror subscribers are active, for 0% idle CPU/GPU.
public final class ScreenStreamCache: NSObject, SCStreamOutput, @unchecked Sendable {
    public static let shared = ScreenStreamCache()

    private let lock = NSLock()
    private var latestImage: CGImage?
    private var latestBounds = ScreenRect(x: 0, y: 0, width: 1440, height: 900)
    private var latestScale = 2.0
    private var latestTime = Date.distantPast
    private var displayID: CGDirectDisplayID = 0
    private var lastAccess = Date.distantPast
    private var stream: SCStream?
    private var currentFPS: Int32 = 4
    private var currentShowsCursor = false
    private var currentWidth = 0
    private var currentHeight = 0
    private var subscribers: [UUID: ScreenFrameSubscriber] = [:]

    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let sampleQueue = DispatchQueue(label: "dev.glide.scstream", qos: .userInteractive)
    private let idleTimeout: TimeInterval = 60

    public func latestFrame(for targetDisplayID: CGDirectDisplayID, maxAge: TimeInterval = 0.5) -> CapturedFrame? {
        let now = Date()
        lock.lock()
        defer { lock.unlock() }
        lastAccess = now
        guard displayID == targetDisplayID,
              let img = latestImage,
              now.timeIntervalSince(latestTime) <= maxAge else { return nil }
        return CapturedFrame(image: img, displayBounds: latestBounds, scaleFactor: latestScale, timestamp: latestTime)
    }

    private func withStateLock<T>(_ body: () -> T) -> T {
        lock.withLock(body)
    }

    @discardableResult
    public func addSubscriber(_ handler: @escaping ScreenFrameSubscriber) -> UUID {
        let id = UUID()
        withStateLock {
            lastAccess = Date()
            subscribers[id] = handler
        }
        return id
    }

    public func removeSubscriber(_ id: UUID) {
        withStateLock {
            subscribers.removeValue(forKey: id)
            lastAccess = Date()
        }
    }

    public var subscriberCount: Int {
        withStateLock { subscribers.count }
    }

    /// Starts (or updates) the shared damage-driven `SCStream` for the active display with password-manager exclusion.
    public func ensureStarted(
        display: SCDisplay,
        excludedApps: [SCRunningApplication],
        fps: Int32 = 4,
        showsCursor: Bool = false
    ) async {
        let dID = display.displayID
        let dFrame = display.frame
        let dWidth = display.width
        let dHeight = display.height
        let clampedFPS = max(1, min(60, fps))

        let (needsStart, existingStream, needsConfigUpdate): (Bool, SCStream?, Bool) = withStateLock {
            lastAccess = Date()
            let needs = (stream == nil || displayID != dID)
            let old = stream
            let cfgChanged = !needs && (currentFPS != clampedFPS || currentShowsCursor != showsCursor)
            if needs { stream = nil }
            return (needs, old, cfgChanged)
        }

        if needsConfigUpdate, let existing = existingStream {
            let config = SCStreamConfiguration()
            config.width = dWidth
            config.height = dHeight
            config.showsCursor = showsCursor
            config.capturesAudio = false
            config.queueDepth = clampedFPS >= 20 ? 3 : 1
            config.minimumFrameInterval = CMTime(value: 1, timescale: clampedFPS)
            config.pixelFormat = kCVPixelFormatType_32BGRA
            if (try? await existing.updateConfiguration(config)) != nil {
                withStateLock {
                    currentFPS = clampedFPS
                    currentShowsCursor = showsCursor
                }
            }
            return
        }

        guard needsStart else { return }
        if let old = existingStream {
            try? await old.stopCapture()
        }

        let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.width = dWidth
        config.height = dHeight
        config.showsCursor = showsCursor
        config.capturesAudio = false
        config.queueDepth = clampedFPS >= 20 ? 3 : 1
        config.minimumFrameInterval = CMTime(value: 1, timescale: clampedFPS) // SCStream only emits on damage
        config.pixelFormat = kCVPixelFormatType_32BGRA

        let newStream = SCStream(filter: filter, configuration: config, delegate: nil)
        do {
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
            try await newStream.startCapture()
            let bounds = ScreenRect(x: dFrame.origin.x, y: dFrame.origin.y, width: dFrame.width, height: dFrame.height)
            let scale = bounds.width > 0 ? Double(dWidth) / bounds.width : 2.0
            withStateLock {
                stream = newStream
                displayID = dID
                latestBounds = bounds
                latestScale = scale
                currentFPS = clampedFPS
                currentShowsCursor = showsCursor
                currentWidth = dWidth
                currentHeight = dHeight
            }
            scheduleIdleStop()
        } catch {
            // Fall back cleanly to one-shot SCScreenshotManager.
        }
    }

    public func stop() async {
        let old: SCStream? = withStateLock {
            let s = stream
            stream = nil
            latestImage = nil
            return s
        }
        if let old {
            try? await old.stopCapture()
        }
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        // Only forward complete damaged frames (skip idle/blank status buffers so idle = 0 bytes/sec).
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }
        guard let buf = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ci = CIImage(cvPixelBuffer: buf)
        guard let cg = ciContext.createCGImage(ci, from: ci.extent) else { return }
        let now = Date()
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let (bounds, scale, subs): (ScreenRect, Double, [ScreenFrameSubscriber]) = withStateLock {
            latestImage = cg
            latestTime = now
            return (latestBounds, latestScale, Array(subscribers.values))
        }
        guard !subs.isEmpty else { return }
        let frame = CapturedFrame(image: cg, displayBounds: bounds, scaleFactor: scale, timestamp: now)
        let box = PixelBufferBox(buf, pts: pts.isValid ? pts : CMTime(seconds: now.timeIntervalSinceReferenceDate, preferredTimescale: 600))
        for sub in subs {
            sub(frame, box)
        }
    }

    private func scheduleIdleStop() {
        let delay = idleTimeout
        Task.detached(priority: .utility) { [weak self] in
            while let self {
                try? await Task.sleep(for: .seconds(delay / 2))
                let (idle, alive): (Bool, Bool) = self.withStateLock {
                    let isAlive = self.stream != nil
                    let hasSubs = !self.subscribers.isEmpty
                    let isIdle = !hasSubs && Date().timeIntervalSince(self.lastAccess) >= delay && isAlive
                    return (isIdle, isAlive)
                }
                if idle {
                    await self.stop()
                    break
                }
                if !alive { break }
            }
        }
    }
}

/// Captures the active display via persistent `ScreenStreamCache` (<1 ms warm) or one-shot `ScreenCaptureKit`,
/// excluding password managers and Glide's own overlay directly at the OS WindowServer compositor level.
public enum ScreenCapturer {
    public enum CaptureError: Error, LocalizedError {
        case noDisplay
        case permissionDenied
        case encodingFailed

        public var errorDescription: String? {
            switch self {
            case .noDisplay: return "No active display found."
            case .permissionDenied: return "Screen Recording permission is required."
            case .encodingFailed: return "Failed to encode JPEG screenshot."
            }
        }
    }

    public static func captureActiveDisplay(excludedBundleIDs: [String]) async throws -> CapturedFrame {
        guard CGPreflightScreenCaptureAccess() else {
            throw CaptureError.permissionDenied
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mouseLocation = await MainActor.run { NSEvent.mouseLocation }
        let mainHeight = await MainActor.run { NSScreen.screens.first?.frame.height ?? 900 }
        let flippedMouseY = mainHeight - mouseLocation.y

        let display = content.displays.first { d in
            let r = d.frame
            return mouseLocation.x >= r.minX && mouseLocation.x <= r.maxX &&
                flippedMouseY >= r.minY && flippedMouseY <= r.maxY
        } ?? content.displays.first

        guard let display else { throw CaptureError.noDisplay }

        // Fast path: <1 ms from the persistent idle SCStream IOSurface cache.
        if let cached = ScreenStreamCache.shared.latestFrame(for: display.displayID, maxAge: 0.5) {
            return cached
        }

        let excludedSet = Set(excludedBundleIDs)
        let excludedApps = content.applications.filter { excludedSet.contains($0.bundleIdentifier) }

        let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.width = display.width
        config.height = display.height
        config.showsCursor = false
        config.capturesAudio = false

        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let bounds = ScreenRect(
            x: display.frame.origin.x,
            y: display.frame.origin.y,
            width: display.frame.width,
            height: display.frame.height
        )
        let scale = bounds.width > 0 ? Double(image.width) / bounds.width : 1.0

        // Warm the persistent stream in the background for subsequent calls (no further reads of display/excludedApps below).
        let streamDisplay = display
        let streamExcluded = excludedApps
        Task.detached(priority: .utility) {
            await ScreenStreamCache.shared.ensureStarted(display: streamDisplay, excludedApps: streamExcluded)
        }
        return CapturedFrame(image: image, displayBounds: bounds, scaleFactor: scale, timestamp: Date())
    }

    /// Starts or updates the shared damage-driven `SCStream` for the active display (used by Remote UI Mirror).
    /// Password managers in `excludedBundleIDs` are automatically excluded at the OS compositor level.
    public static func startActiveDisplayStream(
        excludedBundleIDs: [String],
        fps: Int32 = 10,
        showsCursor: Bool = true
    ) async throws -> ScreenRect {
        guard CGPreflightScreenCaptureAccess() else {
            throw CaptureError.permissionDenied
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw CaptureError.noDisplay
        }
        let excludedSet = Set(excludedBundleIDs)
        let excludedApps = content.applications.filter { excludedSet.contains($0.bundleIdentifier) }
        await ScreenStreamCache.shared.ensureStarted(display: display, excludedApps: excludedApps, fps: fps, showsCursor: showsCursor)
        return ScreenRect(x: display.frame.origin.x, y: display.frame.origin.y, width: display.frame.width, height: display.frame.height)
    }

    /// Returns a downscaled copy of `image` if its width exceeds `maxWidth` (ensuring even dimensions for video encoders).
    public static func resize(image: CGImage, maxWidth: Int) -> CGImage {
        let clamped = max(64, maxWidth)
        guard image.width > clamped else { return image }
        let ratio = Double(clamped) / Double(image.width)
        let targetW = clamped - (clamped % 2)
        let rawH = max(2, Int((Double(image.height) * ratio).rounded()))
        let targetH = rawH - (rawH % 2)
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return image }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage() ?? image
    }

    /// Encodes a `CGImage` directly to JPEG without resizing.
    public static func encodeJPEGRaw(image: CGImage, quality: Double = 0.68) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CaptureError.encodingFailed
        }
        let opts = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(dest, image, opts)
        guard CGImageDestinationFinalize(dest) else {
            throw CaptureError.encodingFailed
        }
        return data as Data
    }

    /// Downscales (and optionally crops to a normalized ROI) and encodes a compact JPEG.
    public static func encodeJPEG(
        image: CGImage,
        normalizedROI: ScreenRect? = nil,
        maxWidth: Int = 1024,
        quality: Double = 0.68
    ) throws -> Data {
        var working = image
        if let roi = normalizedROI, !(roi.x <= 0.01 && roi.y <= 0.01 && roi.width >= 0.98 && roi.height >= 0.98) {
            let cropRect = CGRect(
                x: roi.x * Double(image.width),
                y: roi.y * Double(image.height),
                width: max(32, roi.width * Double(image.width)),
                height: max(32, roi.height * Double(image.height))
            )
            if let cropped = image.cropping(to: cropRect.integral) {
                working = cropped
            }
        }

        if working.width > maxWidth {
            let ratio = Double(maxWidth) / Double(working.width)
            let targetW = maxWidth
            let targetH = max(1, Int((Double(working.height) * ratio).rounded()))
            if let ctx = CGContext(
                data: nil,
                width: targetW,
                height: targetH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) {
                ctx.interpolationQuality = .medium
                ctx.draw(working, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
                if let resized = ctx.makeImage() {
                    working = resized
                }
            }
        }

        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CaptureError.encodingFailed
        }
        let opts = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(dest, working, opts)
        guard CGImageDestinationFinalize(dest) else {
            throw CaptureError.encodingFailed
        }
        return data as Data
    }

    /// Draws subtle numbered Set-of-Mark (SoM) badges onto an image copy only when escalating to Tier 5 Vision.
    public static func annotateSetOfMark(
        image: CGImage,
        elements: [ScreenElement],
        displayBounds: ScreenRect,
        maxBadges: Int = 60
    ) -> CGImage {
        let w = image.width
        let h = image.height
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return image }

        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let sx = Double(w) / max(1, displayBounds.width)
        let sy = Double(h) / max(1, displayBounds.height)

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: max(11, CGFloat(11 * sx)), weight: .bold),
            .foregroundColor: NSColor.black,
        ]

        for el in elements.prefix(maxBadges) {
            let rx = (el.frame.x - displayBounds.x) * sx
            let ryTop = (el.frame.y - displayBounds.y) * sy
            let rw = el.frame.width * sx
            let rh = el.frame.height * sy
            let cgY = Double(h) - ryTop - rh

            ctx.setStrokeColor(NSColor.systemAmberFallback.withAlphaComponent(0.9).cgColor)
            ctx.setLineWidth(max(1.5, CGFloat(1.5 * sx)))
            ctx.stroke(CGRect(x: rx, y: cgY, width: rw, height: rh))

            let text = "\(el.index)" as NSString
            let textSize = text.size(withAttributes: attrs)
            let pillY = cgY + rh - Double(textSize.height) - 2.0
            let pill = CGRect(x: rx, y: pillY, width: Double(textSize.width) + 6.0, height: Double(textSize.height) + 2.0)
            ctx.setFillColor(NSColor.systemAmberFallback.cgColor)
            ctx.fill(pill)
            text.draw(at: CGPoint(x: pill.minX + 3, y: pill.minY + 1), withAttributes: attrs)
        }

        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage() ?? image
    }
}

private extension NSColor {
    static var systemAmberFallback: NSColor {
        NSColor(srgbRed: 0.91, green: 0.64, blue: 0.29, alpha: 1.0)
    }
}
