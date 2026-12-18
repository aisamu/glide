import Accelerate
import CoreGraphics
import Foundation

public struct FrameDiffResult: Sendable {
    public var dHash: UInt64
    public var unchanged: Bool
    public var hammingDistance: Int
    /// Normalized [0, 1] bounding rectangles of changed tiles (in top-left coordinates).
    public var changedNormalizedRects: [ScreenRect]
    /// Union of all changed regions, expanded slightly for context.
    public var unionNormalizedRect: ScreenRect?
    /// Per-tile 64-bit hashes for fast stale-target region verification before clicking.
    public var tileHashes: [UInt64]
    public var gridCols: Int
    public var gridRows: Int
}

/// Ultra-fast SIMD/Accelerate frame diffing (<1 ms per Retina frame).
/// Skips unchanged frames and isolates changed ROI bounding boxes to slash image tokens.
public enum FrameDiffer {
    public static let defaultCols = 8
    public static let defaultRows = 6

    public static func analyze(
        image: CGImage,
        previousHash: UInt64?,
        previousTiles: [UInt64]?,
        cols: Int = defaultCols,
        rows: Int = defaultRows
    ) -> FrameDiffResult {
        let thumbW = cols * 9
        let thumbH = rows * 8
        var gray = [UInt8](repeating: 0, count: thumbW * thumbH)

        let colorSpace = CGColorSpaceCreateDeviceGray()
        let ok = gray.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx = CGContext(
                data: ptr.baseAddress,
                width: thumbW,
                height: thumbH,
                bitsPerComponent: 8,
                bytesPerRow: thumbW,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: thumbW, height: thumbH))
            return true
        }

        guard ok else {
            return FrameDiffResult(
                dHash: 0,
                unchanged: false,
                hammingDistance: 64,
                changedNormalizedRects: [ScreenRect(x: 0, y: 0, width: 1, height: 1)],
                unionNormalizedRect: ScreenRect(x: 0, y: 0, width: 1, height: 1),
                tileHashes: [],
                gridCols: cols,
                gridRows: rows
            )
        }

        // Compute per-tile 64-bit dHash (9x8 grayscale block -> 8x8 horizontal gradient bits).
        var tiles = [UInt64](repeating: 0, count: cols * rows)
        for r in 0..<rows {
            for c in 0..<cols {
                var h: UInt64 = 0
                var bit: UInt64 = 1
                for y in 0..<8 {
                    let rowOffset = (r * 8 + y) * thumbW + (c * 9)
                    for x in 0..<8 {
                        if gray[rowOffset + x] > gray[rowOffset + x + 1] {
                            h |= bit
                        }
                        bit &<<= 1
                    }
                }
                tiles[r * cols + c] = h
            }
        }

        // Compute global 64-bit dHash by downsampling our already-tiny grayscale buffer via vImage.
        let globalHash = computeGlobalDHash(from: gray, width: thumbW, height: thumbH)
        let hamming = previousHash.map { ($0 ^ globalHash).nonzeroBitCount } ?? 64

        guard let prevTiles = previousTiles, prevTiles.count == tiles.count else {
            return FrameDiffResult(
                dHash: globalHash,
                unchanged: false,
                hammingDistance: hamming,
                changedNormalizedRects: [ScreenRect(x: 0, y: 0, width: 1, height: 1)],
                unionNormalizedRect: ScreenRect(x: 0, y: 0, width: 1, height: 1),
                tileHashes: tiles,
                gridCols: cols,
                gridRows: rows
            )
        }

        var changed: [ScreenRect] = []
        let tw = 1.0 / Double(cols)
        let th = 1.0 / Double(rows)
        for r in 0..<rows {
            for c in 0..<cols {
                let idx = r * cols + c
                let dist = (tiles[idx] ^ prevTiles[idx]).nonzeroBitCount
                if dist >= 3 {
                    changed.append(ScreenRect(x: Double(c) * tw, y: Double(r) * th, width: tw, height: th))
                }
            }
        }

        let unchanged = hamming <= 1 && changed.isEmpty
        var unionRect: ScreenRect? = nil
        for rect in changed {
            unionRect = unionRect?.union(rect) ?? rect
        }
        if let u = unionRect {
            unionRect = u.expanded(by: 0.04).clamped(to: ScreenRect(x: 0, y: 0, width: 1, height: 1))
        }

        return FrameDiffResult(
            dHash: globalHash,
            unchanged: unchanged,
            hammingDistance: hamming,
            changedNormalizedRects: changed,
            unionNormalizedRect: unionRect,
            tileHashes: tiles,
            gridCols: cols,
            gridRows: rows
        )
    }

    /// Checks whether the tile covering a normalized point has changed (stale-target guard before clicking).
    public static func regionChanged(
        normalizedX: Double,
        normalizedY: Double,
        beforeTiles: [UInt64],
        afterTiles: [UInt64],
        cols: Int = defaultCols,
        rows: Int = defaultRows,
        threshold: Int = 5
    ) -> Bool {
        guard beforeTiles.count == cols * rows, afterTiles.count == cols * rows else { return false }
        guard normalizedX.isFinite, normalizedY.isFinite else { return false }
        let c = max(0, min(cols - 1, Int(max(0.0, min(1.0, normalizedX)) * Double(cols))))
        let r = max(0, min(rows - 1, Int(max(0.0, min(1.0, normalizedY)) * Double(rows))))
        let idx = r * cols + c
        return (beforeTiles[idx] ^ afterTiles[idx]).nonzeroBitCount >= threshold
    }

    private static func computeGlobalDHash(from gray: [UInt8], width: Int, height: Int) -> UInt64 {
        let gw = 9
        let gh = 8
        var small = [UInt8](repeating: 0, count: gw * gh)
        gray.withUnsafeBytes { srcRaw in
            small.withUnsafeMutableBytes { dstRaw in
                guard let srcBase = srcRaw.baseAddress, let dstBase = dstRaw.baseAddress else { return }
                var src = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcBase),
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: width
                )
                var dst = vImage_Buffer(
                    data: dstBase,
                    height: vImagePixelCount(gh),
                    width: vImagePixelCount(gw),
                    rowBytes: gw
                )
                _ = vImageScale_Planar8(&src, &dst, nil, vImage_Flags(kvImageNoFlags))
            }
        }
        var h: UInt64 = 0
        var bit: UInt64 = 1
        for y in 0..<8 {
            for x in 0..<8 {
                if small[y * gw + x] > small[y * gw + x + 1] {
                    h |= bit
                }
                bit &<<= 1
            }
        }
        return h
    }
}
