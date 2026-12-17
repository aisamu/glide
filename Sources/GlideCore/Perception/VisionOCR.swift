import CoreGraphics
import Foundation
import Vision

/// Apple Neural Engine accelerated OCR via `VNRecognizeTextRequest` (zero model download).
public enum VisionOCR {
    public static func recognize(
        image: CGImage,
        displayBounds: ScreenRect,
        fast: Bool = true,
        languages: [String] = [],
        regionOfInterest: CGRect? = nil,
        minimumTextHeight: Float = 0.0
    ) async throws -> [ScreenElement] {
        try await withCheckedThrowingContinuation { continuation in
            let request = VNRecognizeTextRequest { req, err in
                if let err {
                    continuation.resume(throwing: err)
                    return
                }
                let observations = (req.results as? [VNRecognizedTextObservation]) ?? []
                var out: [ScreenElement] = []
                out.reserveCapacity(observations.count)
                for obs in observations {
                    guard let best = obs.topCandidates(1).first else { continue }
                    let text = best.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty, best.confidence >= 0.45 else { continue }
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
                continuation.resume(returning: out)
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
}
