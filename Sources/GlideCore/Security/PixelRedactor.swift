import CoreGraphics
import Foundation
import Vision

/// On-device pixel redaction shield that overlays opaque dark bars directly onto `CGImage`
/// screenshots over `AXSecureTextField` frames and Vision-OCR-detected secrets (API keys,
/// JWTs, PEM blocks, credit cards, IBANs, SSNs, and soft-wrapped multi-line secrets) BEFORE
/// any pixels are Set-of-Mark annotated or encoded for cloud/remote transport.
/// Adapted from Benson's `PrivacyRedactor` (MIT).
public enum PixelRedactor {
    /// Overlays opaque redaction bars directly onto `image` at the specified `CGContext` bottom-left pixel rects.
    public static func applyBlockedRects(_ rects: [CGRect], to image: CGImage) -> CGImage {
        guard !rects.isEmpty else { return image }
        let imgW = CGFloat(image.width)
        let imgH = CGFloat(image.height)
        let preferredCS = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        let fallbackCS = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: preferredCS,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) ?? CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: fallbackCS,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        guard let ctx else { return image }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: imgW, height: imgH))
        ctx.setFillColor(CGColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0))
        for box in rects {
            ctx.fill(box)
        }
        return ctx.makeImage() ?? image
    }

    /// Converts top-left logical `ScreenRect`s (e.g. `AXSecureTextField` frames) into `CGContext`
    /// bottom-left pixel rects for `image`.
    public static func pixelRects(
        forLogicalRects rects: [ScreenRect],
        displayBounds: ScreenRect,
        imageWidth: Int,
        imageHeight: Int,
        padding: CGFloat = 4
    ) -> [CGRect] {
        guard !rects.isEmpty, displayBounds.width > 0, displayBounds.height > 0 else { return [] }
        let imgW = CGFloat(imageWidth)
        let imgH = CGFloat(imageHeight)
        let sx = imgW / CGFloat(displayBounds.width)
        let sy = imgH / CGFloat(displayBounds.height)

        var out: [CGRect] = []
        out.reserveCapacity(rects.count)
        for r in rects where !r.isEmpty {
            let x = CGFloat(r.x - displayBounds.x) * sx - padding
            let topY = CGFloat(r.y - displayBounds.y) * sy
            let w = CGFloat(r.width) * sx + padding * 2
            let h = CGFloat(r.height) * sy + padding * 2
            let cgY = imgH - topY - CGFloat(r.height) * sy - padding
            let clampedX = max(0, min(imgW, x))
            let clampedY = max(0, min(imgH, cgY))
            let clampedW = max(0, min(imgW - clampedX, w))
            let clampedH = max(0, min(imgH - clampedY, h))
            if clampedW > 0 && clampedH > 0 {
                out.append(CGRect(x: clampedX, y: clampedY, width: clampedW, height: clampedH))
            }
        }
        return out
    }

    /// Detects secret-bearing bounding boxes in `observations` (including multi-line PEM blocks
    /// and soft-wrapped two-line API keys/JWTs) and returns pixel rects in CGContext bottom-left coordinates.
    public static func secretPixelRects(
        from observations: [VNRecognizedTextObservation],
        imageWidth: Int,
        imageHeight: Int
    ) -> [CGRect] {
        guard !observations.isEmpty else { return [] }
        let imgW = CGFloat(imageWidth)
        let imgH = CGFloat(imageHeight)
        let padX: CGFloat = 6
        let padY: CGFloat = 4

        func lineRect(for bb: CGRect) -> CGRect {
            CGRect(
                x: max(0, bb.origin.x * imgW - padX),
                y: max(0, bb.origin.y * imgH - padY),
                width: min(imgW, bb.width * imgW + padX * 2),
                height: min(imgH, bb.height * imgH + padY * 2)
            )
        }

        let lines: [(obs: VNRecognizedTextObservation, text: String)] = observations.compactMap { obs in
            guard let str = obs.topCandidates(1).first?.string else { return nil }
            return (obs, str)
        }

        var boxesToMask: [CGRect] = []
        var maskedIndices: Set<Int> = []

        for (idx, line) in lines.enumerated() {
            let bb = line.obs.boundingBox
            let upper = line.text.uppercased()
            let isPEMFooter = upper.contains("-----END") && upper.contains("PRIVATE KEY-----")
            if SecretScrubber.containsSecret(line.text) {
                let isPEMHeader = upper.contains("BEGIN") && upper.contains("PRIVATE KEY")
                if isPEMHeader {
                    let dropHeight = min(bb.origin.y * imgH, max(160, bb.height * imgH * 14))
                    let rect = CGRect(
                        x: max(0, bb.origin.x * imgW - padX),
                        y: max(0, bb.origin.y * imgH - dropHeight),
                        width: min(imgW, max(bb.width * imgW * 1.4, 380) + padX * 2),
                        height: dropHeight + bb.height * imgH + padY * 2
                    )
                    boxesToMask.append(rect)
                } else {
                    boxesToMask.append(lineRect(for: bb))
                }
                maskedIndices.insert(idx)
            } else if isPEMFooter {
                let topEdge = bb.maxY * imgH
                let riseHeight = min(max(0, imgH - topEdge), max(160, bb.height * imgH * 14))
                let rectY = max(0, bb.origin.y * imgH - padY)
                let rect = CGRect(
                    x: max(0, bb.origin.x * imgW - padX),
                    y: rectY,
                    width: min(imgW, max(bb.width * imgW * 1.4, 380) + padX * 2),
                    height: min(max(0, imgH - rectY), riseHeight + bb.height * imgH + padY * 2)
                )
                boxesToMask.append(rect)
                maskedIndices.insert(idx)
            }
        }

        // Scan adjacent vertically-consecutive lines (top-to-bottom in Vision bottom-left coords)
        // so soft-wrapped API keys/JWTs get both lines masked.
        let sortedIndices = lines.indices.sorted { a, b in
            let ba = lines[a].obs.boundingBox
            let bb = lines[b].obs.boundingBox
            if abs(ba.midY - bb.midY) > 0.002 { return ba.midY > bb.midY }
            return ba.minX < bb.minX
        }
        if sortedIndices.count >= 2 {
            for pos in 0..<(sortedIndices.count - 1) {
                let i = sortedIndices[pos]
                let j = sortedIndices[pos + 1]
                if maskedIndices.contains(i) && maskedIndices.contains(j) { continue }
                let bi = lines[i].obs.boundingBox
                let bj = lines[j].obs.boundingBox
                let avgH = max(0.004, (bi.height + bj.height) * 0.5)
                let verticalGap = bi.midY - bj.midY
                guard verticalGap >= 0, verticalGap <= avgH * 2.2 else { continue }
                if SecretScrubber.containsSecret(lines[i].text + lines[j].text) {
                    if maskedIndices.insert(i).inserted {
                        boxesToMask.append(lineRect(for: bi))
                    }
                    if maskedIndices.insert(j).inserted {
                        boxesToMask.append(lineRect(for: bj))
                    }
                }
            }
        }

        return boxesToMask
    }

    /// Runs single-pass Vision OCR (or reuses `existingObservations` if already run for this frame),
    /// overlays opaque bars over detected secrets and `extraBlockedRects` (CGContext bottom-left pixel rects),
    /// and returns `(redactedImage, redactedCount, observations)`.
    public static func redactImageWithObservations(
        _ image: CGImage,
        extraBlockedRects: [CGRect] = [],
        existingObservations: [VNRecognizedTextObservation]? = nil
    ) -> (image: CGImage, redactedCount: Int, observations: [VNRecognizedTextObservation]) {
        let observations: [VNRecognizedTextObservation]
        if let existing = existingObservations {
            observations = existing
        } else {
            var captured: [VNRecognizedTextObservation] = []
            let req = VNRecognizeTextRequest { request, _ in
                if let results = request.results as? [VNRecognizedTextObservation] {
                    captured = results
                }
            }
            req.recognitionLevel = .fast
            req.usesLanguageCorrection = false
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            try? handler.perform([req])
            observations = captured
        }

        var boxes = extraBlockedRects
        boxes.append(contentsOf: secretPixelRects(from: observations, imageWidth: image.width, imageHeight: image.height))
        guard !boxes.isEmpty else {
            return (image, 0, observations)
        }
        return (applyBlockedRects(boxes, to: image), boxes.count, observations)
    }
}
