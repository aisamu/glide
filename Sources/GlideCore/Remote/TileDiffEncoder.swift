import CoreGraphics
import Foundation

public enum RemoteBinaryType: UInt8, Sendable {
    case fullJPEG = 0x01
    case tilePatch = 0x02
    case videoConfig = 0x03
    case videoChunk = 0x04
    case clientPCM16 = 0x10
}

/// Tier-1 mirror encoder: reuses `FrameDiffer`'s 8×6 grid to send one downscaled base JPEG (`0x01`)
/// followed by only the changed JPEG tiles (`0x02`, ~2–15 KB each). Returns `nil` when unchanged (0 B/s idle).
public final class TileDiffEncoder: @unchecked Sendable {
    private let lock = NSLock()
    private var previousHash: UInt64?
    private var previousTiles: [UInt64]?
    private var lastWidth = 0
    private var lastHeight = 0
    private var seq: UInt16 = 0
    private var forceNextKeyframe = true

    public let cols: Int
    public let rows: Int

    public init(cols: Int = FrameDiffer.defaultCols, rows: Int = FrameDiffer.defaultRows) {
        self.cols = cols
        self.rows = rows
    }

    public func requestKeyframe() {
        lock.withLock { forceNextKeyframe = true }
    }

    public func reset() {
        lock.withLock {
            previousHash = nil
            previousTiles = nil
            lastWidth = 0
            lastHeight = 0
            forceNextKeyframe = true
        }
    }

    /// Encodes `image` into a compact binary frame (`0x01` full JPEG or `0x02` tile patches),
    /// or returns `nil` if the frame matches the previous state.
    public func encode(
        image: CGImage,
        maxWidth: Int = 1280,
        baseQuality: Double = 0.66,
        tileQuality: Double = 0.60
    ) -> Data? {
        let scaled = ScreenCapturer.resize(image: image, maxWidth: maxWidth)
        let w = scaled.width
        let h = scaled.height
        guard w > 0, h > 0 else { return nil }

        let (prevHash, prevTiles, prevW, prevH, mustKey, nextSeq): (UInt64?, [UInt64]?, Int, Int, Bool, UInt16) = lock.withLock {
            let s = seq
            seq &+= 1
            return (previousHash, previousTiles, lastWidth, lastHeight, forceNextKeyframe, s)
        }

        let diff = FrameDiffer.analyze(image: scaled, previousHash: prevHash, previousTiles: prevTiles, cols: cols, rows: rows)
        let dimsChanged = (w != prevW || h != prevH)
        let needsFull = mustKey || dimsChanged || prevTiles == nil || diff.changedNormalizedRects.count > (cols * rows * 55 / 100)

        if !needsFull && diff.unchanged {
            return nil
        }

        if needsFull {
            guard let jpeg = try? ScreenCapturer.encodeJPEGRaw(image: scaled, quality: baseQuality) else {
                return nil
            }
            lock.withLock {
                previousHash = diff.dHash
                previousTiles = diff.tileHashes
                lastWidth = w
                lastHeight = h
                forceNextKeyframe = false
            }
            var out = Data(capacity: 7 + jpeg.count)
            out.append(RemoteBinaryType.fullJPEG.rawValue)
            out.appendBE(UInt16(clamping: w))
            out.appendBE(UInt16(clamping: h))
            out.appendBE(nextSeq)
            out.append(jpeg)
            return out
        }

        // Encode only changed tiles using exact pixel-grid boundaries (no seams).
        var tiles: [(x: UInt16, y: UInt16, w: UInt16, h: UInt16, jpeg: Data)] = []
        tiles.reserveCapacity(diff.changedNormalizedRects.count)

        for rect in diff.changedNormalizedRects {
            let col = max(0, min(cols - 1, Int((rect.x * Double(cols)).rounded())))
            let row = max(0, min(rows - 1, Int((rect.y * Double(rows)).rounded())))
            let x0 = (col * w) / cols
            let y0 = (row * h) / rows
            let x1 = ((col + 1) * w) / cols
            let y1 = ((row + 1) * h) / rows
            let tw = max(1, x1 - x0)
            let th = max(1, y1 - y0)
            let cropRect = CGRect(x: x0, y: y0, width: tw, height: th)
            guard let cropped = scaled.cropping(to: cropRect),
                  let jpeg = try? ScreenCapturer.encodeJPEGRaw(image: cropped, quality: tileQuality) else {
                continue
            }
            tiles.append((UInt16(clamping: x0), UInt16(clamping: y0), UInt16(clamping: tw), UInt16(clamping: th), jpeg))
        }

        guard !tiles.isEmpty else { return nil }
        lock.withLock {
            previousHash = diff.dHash
            previousTiles = diff.tileHashes
            lastWidth = w
            lastHeight = h
            forceNextKeyframe = false
        }

        let payloadBytes = tiles.reduce(0) { $0 + 12 + $1.jpeg.count }
        var out = Data(capacity: 4 + payloadBytes)
        out.append(RemoteBinaryType.tilePatch.rawValue)
        out.appendBE(nextSeq)
        out.append(UInt8(clamping: tiles.count))
        for t in tiles {
            out.appendBE(t.x)
            out.appendBE(t.y)
            out.appendBE(t.w)
            out.appendBE(t.h)
            out.appendBE(UInt32(clamping: t.jpeg.count))
            out.append(t.jpeg)
        }
        return out
    }
}

extension Data {
    mutating func appendBE(_ value: UInt16) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    mutating func appendBE(_ value: UInt32) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }
}
