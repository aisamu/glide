import CoreGraphics
import Foundation
@preconcurrency import Vision

/// Immutable Sendable wrapper around Vision OCR results so a single ANE pass can cross actor boundaries cleanly.
public struct VisionObservationBatch: @unchecked Sendable {
    public let observations: [VNRecognizedTextObservation]
    public init(_ observations: [VNRecognizedTextObservation]) {
        self.observations = observations
    }
}

/// Exact substring OCR match with top-left logical screen frame and center point.
public struct OCRHit: Sendable, Equatable {
    public var text: String
    public var frame: ScreenRect
    public var center: CGPoint
    public var confidence: Double

    public init(text: String, frame: ScreenRect, center: CGPoint, confidence: Double) {
        self.text = text
        self.frame = frame
        self.center = center
        self.confidence = confidence
    }
}

/// Apple Neural Engine accelerated OCR via `VNRecognizeTextRequest` (zero model download).
/// Supports single-pass observation reuse, secret-line filtering, and exact substring bounding boxes.
public enum VisionOCR {
    /// Runs `VNRecognizeTextRequest` and returns raw `VNRecognizedTextObservation`s so callers can share
    /// a single ANE OCR pass across element extraction, pixel redaction, and substring text lookup.
    public static func recognizeObservationBatch(
        image: CGImage,
        fast: Bool = true,
        languages: [String] = [],
        regionOfInterest: CGRect? = nil,
        minimumTextHeight: Float = 0.0
    ) async throws -> VisionObservationBatch {
        try await withCheckedThrowingContinuation { continuation in
            let request = VNRecognizeTextRequest { req, err in
                if let err {
                    continuation.resume(throwing: err)
                    return
                }
                let observations = (req.results as? [VNRecognizedTextObservation]) ?? []
                continuation.resume(returning: VisionObservationBatch(observations))
            }
            request.recognitionLevel = fast ? .fast : .accurate
            request.usesLanguageCorrection = !fast
            request.automaticallyDetectsLanguage = languages.isEmpty
            if !languages.isEmpty {
                request.recognitionLanguages = languages
            }
            if let roi = regionOfInterest {
                request.regionOfInterest = roi
            }
            if minimumTextHeight > 0 {
                request.minimumTextHeight = minimumTextHeight
            }
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            do {
                try handler.perform([request])
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    public static func recognizeObservations(
        image: CGImage,
        fast: Bool = true,
        languages: [String] = [],
        regionOfInterest: CGRect? = nil,
        minimumTextHeight: Float = 0.0
    ) async throws -> [VNRecognizedTextObservation] {
        try await recognizeObservationBatch(
            image: image,
            fast: fast,
            languages: languages,
            regionOfInterest: regionOfInterest,
            minimumTextHeight: minimumTextHeight
        ).observations
    }

    /// Converts pre-computed Vision observations into `ScreenElement`s, omitting secret-bearing lines when
    /// `privacyShieldEnabled` is true.
    public static func elements(
        from observations: [VNRecognizedTextObservation],
        displayBounds: ScreenRect,
        privacyShieldEnabled: Bool = true
    ) -> [ScreenElement] {
        var out: [ScreenElement] = []
        out.reserveCapacity(observations.count)
        for obs in observations {
            guard let best = obs.topCandidates(1).first else { continue }
            let text = best.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, best.confidence >= 0.45 else { continue }
            if privacyShieldEnabled && SecretScrubber.containsSecret(text) {
                continue
            }
            // Vision uses bottom-left normalized coords; convert to top-left screen points.
            let bb = obs.boundingBox
            let x = displayBounds.x + bb.origin.x * displayBounds.width
            let y = displayBounds.y + (1.0 - bb.origin.y - bb.size.height) * displayBounds.height
            let w = bb.size.width * displayBounds.width
            let h = bb.size.height * displayBounds.height
            out.append(ScreenElement(
                index: 0,
                role: "AXStaticText",
                label: text,
                frame: ScreenRect(x: x, y: y, width: w, height: h),
                source: .visionOCR,
                confidence: Double(best.confidence)
            ))
        }
        return out
    }

    public static func recognize(
        image: CGImage,
        displayBounds: ScreenRect,
        fast: Bool = true,
        languages: [String] = [],
        regionOfInterest: CGRect? = nil,
        minimumTextHeight: Float = 0.0,
        privacyShieldEnabled: Bool = true
    ) async throws -> [ScreenElement] {
        let observations = try await recognizeObservations(
            image: image,
            fast: fast,
            languages: languages,
            regionOfInterest: regionOfInterest,
            minimumTextHeight: minimumTextHeight
        )
        return elements(from: observations, displayBounds: displayBounds, privacyShieldEnabled: privacyShieldEnabled)
    }

    /// Searches pre-computed Vision OCR observations for `query`, computing exact matched substring bounding
    /// boxes via `top.boundingBox(for: matchRange)` (instead of whole OCR lines), skipping secret-bearing lines,
    /// and preferring exact-line hits nearest to `nearPoint`.
    public static func searchObservations(
        _ observations: [VNRecognizedTextObservation],
        query: String,
        displayBounds: ScreenRect,
        privacyShieldEnabled: Bool = true,
        nearPoint: CGPoint? = nil
    ) -> OCRHit? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let qLow = q.lowercased()
        guard !qLow.isEmpty, !observations.isEmpty else { return nil }

        var candidates: [(hit: OCRHit, isExact: Bool)] = []
        for obs in observations {
            guard let top = obs.topCandidates(1).first else { continue }
            let str = top.string
            if privacyShieldEnabled && SecretScrubber.containsSecret(str) {
                continue
            }
            let trimmedLow = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isExactLine = (trimmedLow == qLow)
            var searchStart = str.startIndex
            while let matchRange = str.range(of: q, options: [.caseInsensitive], range: searchStart..<str.endIndex) {
                let bb: CGRect
                if let subBox = try? top.boundingBox(for: matchRange)?.boundingBox,
                   subBox.width > 0.0005, subBox.height > 0.0005 {
                    bb = subBox
                } else {
                    bb = obs.boundingBox
                }
                let x = displayBounds.x + bb.origin.x * displayBounds.width
                let y = displayBounds.y + (1.0 - bb.origin.y - bb.height) * displayBounds.height
                let w = bb.width * displayBounds.width
                let h = bb.height * displayBounds.height
                let rect = ScreenRect(x: x, y: y, width: w, height: h)
                let matchedText = String(str[matchRange])
                candidates.append((
                    hit: OCRHit(
                        text: matchedText,
                        frame: rect,
                        center: CGPoint(x: rect.midX, y: rect.midY),
                        confidence: Double(top.confidence)
                    ),
                    isExact: isExactLine
                ))
                searchStart = matchRange.upperBound
            }
        }
        return selectBestOCRHit(candidates, nearPoint: nearPoint)
    }

    /// Single-pass Vision OCR text finder returning an exact substring bounding box.
    public static func findText(
        _ query: String,
        in image: CGImage,
        displayBounds: ScreenRect,
        privacyShieldEnabled: Bool = true,
        nearPoint: CGPoint? = nil,
        fast: Bool = true
    ) async throws -> OCRHit? {
        let observations = try await recognizeObservations(image: image, fast: fast)
        return searchObservations(
            observations,
            query: query,
            displayBounds: displayBounds,
            privacyShieldEnabled: privacyShieldEnabled,
            nearPoint: nearPoint
        )
    }

    /// Ranks candidate OCR hits: exact-line matches first, then nearest to `nearPoint` (or highest confidence).
    public static func selectBestOCRHit(
        _ candidates: [(hit: OCRHit, isExact: Bool)],
        nearPoint: CGPoint?
    ) -> OCRHit? {
        guard !candidates.isEmpty else { return nil }
        let exact = candidates.filter(\.isExact)
        let pool = exact.isEmpty ? candidates : exact
        if let near = nearPoint {
            return pool.min { a, b in
                let da = hypot(a.hit.center.x - near.x, a.hit.center.y - near.y)
                let db = hypot(b.hit.center.x - near.x, b.hit.center.y - near.y)
                if abs(da - db) > 1.0 { return da < db }
                return a.hit.confidence > b.hit.confidence
            }?.hit
        }
        return pool.max(by: { $0.hit.confidence < $1.hit.confidence })?.hit
    }
}
