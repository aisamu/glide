import Accelerate
import CoreGraphics
import CoreVideo
import Darwin
import Foundation

public enum RemoteBinaryType: UInt8, Sendable {
    case fullJPEG = 0x01
    case tilePatch = 0x02
    case videoConfig = 0x03
    case videoChunk = 0x04
    case clientPCM16 = 0x10
}

/// Tier-1 mirror encoder: diffs frames on a configurable grid (default 8×6), sends one downscaled
/// base JPEG (`0x01`) followed by only changed JPEG tiles (`0x02`). Returns `nil` when unchanged (0 B/s idle).
/// Backed by vendored `fastlibjpeg` (`CFastJPEG`) with zero-copy strided tile pointers, reusable `vImage`
/// downscale scratch buffers, optional adjacent-tile coalescing, and optional `SCStream` `dirtyRects`.
public final class TileDiffEncoder: @unchecked Sendable {
    public struct Config: Codable, Sendable, Equatable {
        public var cols: Int
        public var rows: Int
        public var maxWidth: Int
        public var baseQuality: Int
        public var tileQuality: Int
        public var fullFrameThresholdRatio: Double
        public var tileHammingThreshold: Int
        public var globalHammingThreshold: Int
        public var coalesceTiles: Bool
        /// `"420"`, `"422"`, `"444"`, or `"auto"` (per-tile 4:4:4 for high-edge UI text, 4:2:0 otherwise).
        public var subsampling: String
        public var autoTextEdgeThreshold: Double
        public var optimizeCoding: Bool
        public var omitJFIF: Bool
        public var threads: Int
        public var useFastJPEG: Bool
        public var useDirtyRects: Bool
        /// When `true`, uses exact SIMD-accelerated `memcmp` per tile against the previous frame
        /// (0 missed glyphs, ~0.1 ms on M1) instead of sparse dHash Hamming distance.
        public var exactPixelDiff: Bool
        public var customQTableLuma: [UInt8]?
        public var customQTableChroma: [UInt8]?

        public init(
            cols: Int = 12,
            rows: Int = 8,
            maxWidth: Int = 1440,
            baseQuality: Int = 74,
            tileQuality: Int = 68,
            fullFrameThresholdRatio: Double = 0.55,
            tileHammingThreshold: Int = 1,
            globalHammingThreshold: Int = 0,
            coalesceTiles: Bool = true,
            subsampling: String = "420",
            autoTextEdgeThreshold: Double = 20.0,
            optimizeCoding: Bool = true,
            omitJFIF: Bool = false,
            threads: Int = 4,
            useFastJPEG: Bool = true,
            useDirtyRects: Bool = true,
            exactPixelDiff: Bool = true,
            customQTableLuma: [UInt8]? = nil,
            customQTableChroma: [UInt8]? = nil
        ) {
            self.cols = max(1, min(64, cols))
            self.rows = max(1, min(64, rows))
            self.maxWidth = max(64, maxWidth)
            self.baseQuality = max(1, min(100, baseQuality))
            self.tileQuality = max(1, min(100, tileQuality))
            self.fullFrameThresholdRatio = max(0.05, min(1.0, fullFrameThresholdRatio))
            self.tileHammingThreshold = max(1, min(64, tileHammingThreshold))
            self.globalHammingThreshold = max(0, min(64, globalHammingThreshold))
            self.coalesceTiles = coalesceTiles
            self.subsampling = subsampling
            self.autoTextEdgeThreshold = autoTextEdgeThreshold
            self.optimizeCoding = optimizeCoding
            self.omitJFIF = omitJFIF
            self.threads = max(1, threads)
            self.useFastJPEG = useFastJPEG
            self.useDirtyRects = useDirtyRects
            self.exactPixelDiff = exactPixelDiff
            self.customQTableLuma = customQTableLuma
            self.customQTableChroma = customQTableChroma
        }

        /// Legacy ImageIO baseline config for A/B benchmarking.
        public static let legacyImageIO = Config(
            cols: 8,
            rows: 6,
            maxWidth: 1280,
            baseQuality: 66,
            tileQuality: 60,
            tileHammingThreshold: 3,
            globalHammingThreshold: 1,
            coalesceTiles: false,
            subsampling: "420",
            optimizeCoding: false,
            threads: 1,
            useFastJPEG: false,
            useDirtyRects: false,
            exactPixelDiff: false
        )
    }

    private struct GridRect: Equatable {
        var c0: Int
        var r0: Int
        var c1: Int // exclusive
        var r1: Int // exclusive
    }

    private let lock = NSLock()
    private let jpeg = FastJPEGEncoder()
    private var previousHash: UInt64?
    private var previousTiles: [UInt64]?
    private var lastWidth = 0
    private var lastHeight = 0
    private var seq: UInt16 = 0
    private var forceNextKeyframe = true

    // Reusable scratch buffers (zero per-frame heap allocation on steady-state dimensions).
    private var scaledBGRA: [UInt8] = []
    private var cgBGRA: [UInt8] = []
    private var previousBGRA: [UInt8] = []
    private var previousStride = 0
    private var grayThumb: [UInt8] = []
    private var dirtyMask: [Bool] = []
    private var packetScratch = Data()

    public let config: Config
    public var cols: Int { config.cols }
    public var rows: Int { config.rows }

    public init(config: Config = Config()) {
        self.config = config
    }

    public init(cols: Int = FrameDiffer.defaultCols, rows: Int = FrameDiffer.defaultRows) {
        self.config = Config(cols: cols, rows: rows)
    }

    public func requestKeyframe() {
        lock.withLock { forceNextKeyframe = true }
    }

    public func reset() {
        lock.withLock {
            previousHash = nil
            previousTiles = nil
            previousStride = 0
            lastWidth = 0
            lastHeight = 0
            forceNextKeyframe = true
        }
    }

    /// Encodes a `32BGRA` `CVPixelBuffer` directly without allocating a `CGImage` or cropping tiles.
    /// Pass `dirtyRects` (normalized `[0, 1]` top-left coordinates from `SCStreamFrameInfo.dirtyRects`) when available.
    public func encode(
        pixelBuffer: CVPixelBuffer,
        maxWidth: Int? = nil,
        dirtyRects: [ScreenRect]? = nil
    ) -> Data? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return nil
        }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        guard w > 0, h > 0 else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        return encodeBGRA(
            baseAddress: base.assumingMemoryBound(to: UInt8.self),
            width: w,
            height: h,
            stride: stride,
            maxWidth: maxWidth ?? config.maxWidth,
            baseQuality: config.baseQuality,
            tileQuality: config.tileQuality,
            dirtyRects: dirtyRects
        )
    }

    /// Encodes `image` into a compact binary frame (`0x01` full JPEG or `0x02` tile patches),
    /// or returns `nil` if the frame matches the previous state.
    public func encode(
        image: CGImage,
        maxWidth: Int? = nil,
        baseQuality: Double? = nil,
        tileQuality: Double? = nil,
        dirtyRects: [ScreenRect]? = nil
    ) -> Data? {
        let srcW = image.width
        let srcH = image.height
        guard srcW > 0, srcH > 0 else { return nil }

        let targetMaxW = max(64, maxWidth ?? config.maxWidth)
        let (dstW, dstH) = Self.scaledDimensions(width: srcW, height: srcH, maxWidth: targetMaxW)
        let bq = baseQuality.map { Int(($0 * 100.0).rounded()) } ?? config.baseQuality
        let tq = tileQuality.map { Int(($0 * 100.0).rounded()) } ?? config.tileQuality

        lock.lock()
        defer { lock.unlock() }

        let stride = ((dstW * 4) + 63) & ~63
        let needed = stride * dstH
        if cgBGRA.count < needed {
            cgBGRA = [UInt8](repeating: 0, count: needed)
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        let drawn = cgBGRA.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: dstW,
                      height: dstH,
                      bitsPerComponent: 8,
                      bytesPerRow: stride,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else { return false }
            ctx.interpolationQuality = (dstW < srcW) ? .low : .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
            return true
        }
        guard drawn else { return nil }

        return cgBGRA.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return nil }
            return encodeScaledBGRALocked(
                base: base,
                width: dstW,
                height: dstH,
                stride: stride,
                baseQuality: bq,
                tileQuality: tq,
                dirtyRects: dirtyRects
            )
        }
    }

    /// Encodes a packed `32BGRA` buffer (with arbitrary padded row stride) into `0x01` or `0x02`, or `nil` if idle.
    public func encodeBGRA(
        baseAddress: UnsafePointer<UInt8>,
        width srcW: Int,
        height srcH: Int,
        stride srcStride: Int,
        maxWidth: Int? = nil,
        baseQuality: Int? = nil,
        tileQuality: Int? = nil,
        dirtyRects: [ScreenRect]? = nil
    ) -> Data? {
        guard srcW > 0, srcH > 0, srcStride >= srcW * 4 else { return nil }
        let targetMaxW = max(64, maxWidth ?? config.maxWidth)
        let (dstW, dstH) = Self.scaledDimensions(width: srcW, height: srcH, maxWidth: targetMaxW)
        let bq = baseQuality ?? config.baseQuality
        let tq = tileQuality ?? config.tileQuality

        lock.lock()
        defer { lock.unlock() }

        if dstW == srcW && dstH == srcH {
            return encodeScaledBGRALocked(
                base: baseAddress,
                width: srcW,
                height: srcH,
                stride: srcStride,
                baseQuality: bq,
                tileQuality: tq,
                dirtyRects: dirtyRects
            )
        }

        let dstStride = ((dstW * 4) + 63) & ~63
        let needed = dstStride * dstH
        if scaledBGRA.count < needed {
            scaledBGRA = [UInt8](repeating: 0, count: needed)
        }
        var srcBuf = vImage_Buffer(
            data: UnsafeMutableRawPointer(mutating: baseAddress),
            height: vImagePixelCount(srcH),
            width: vImagePixelCount(srcW),
            rowBytes: srcStride
        )
        let scaledOK = scaledBGRA.withUnsafeMutableBytes { dstRaw -> Bool in
            guard let dstBase = dstRaw.baseAddress else { return false }
            var dstBuf = vImage_Buffer(
                data: dstBase,
                height: vImagePixelCount(dstH),
                width: vImagePixelCount(dstW),
                rowBytes: dstStride
            )
            let err = vImageScale_ARGB8888(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags))
            return err == kvImageNoError
        }
        guard scaledOK else { return nil }

        return scaledBGRA.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return nil }
            return encodeScaledBGRALocked(
                base: base,
                width: dstW,
                height: dstH,
                stride: dstStride,
                baseQuality: bq,
                tileQuality: tq,
                dirtyRects: dirtyRects
            )
        }
    }

    private func encodeScaledBGRALocked(
        base: UnsafePointer<UInt8>,
        width w: Int,
        height h: Int,
        stride: Int,
        baseQuality: Int,
        tileQuality: Int,
        dirtyRects: [ScreenRect]?
    ) -> Data? {
        let nextSeq = seq
        seq &+= 1

        let cCount = config.cols
        let rCount = config.rows
        let totalTiles = cCount * rCount
        if dirtyMask.count != totalTiles {
            dirtyMask = [Bool](repeating: false, count: totalTiles)
        } else {
            for i in 0..<totalTiles { dirtyMask[i] = false }
        }

        let dimsChanged = (w != lastWidth || h != lastHeight)
        let mustKey = forceNextKeyframe || dimsChanged || (config.exactPixelDiff ? previousStride == 0 : previousTiles == nil)

        // Compute dirty tiles using SCStream dirtyRects, exact SIMD memcmp, or sparse dHash.
        let useProvidedDirty = config.useDirtyRects && !mustKey && dirtyRects != nil
        var newHash: UInt64 = previousHash ?? 0
        var newTiles: [UInt64]? = previousTiles
        var dirtyCount = 0

        if useProvidedDirty, let rects = dirtyRects {
            if rects.isEmpty {
                return nil
            }
            for rect in rects {
                let c0 = max(0, min(cCount - 1, Int(floor(rect.x * Double(cCount)))))
                let r0 = max(0, min(rCount - 1, Int(floor(rect.y * Double(rCount)))))
                let c1 = max(c0 + 1, min(cCount, Int(ceil((rect.x + rect.width) * Double(cCount)))))
                let r1 = max(r0 + 1, min(rCount, Int(ceil((rect.y + rect.height) * Double(rCount)))))
                for r in r0..<r1 {
                    for c in c0..<c1 {
                        let idx = r * cCount + c
                        if !dirtyMask[idx] {
                            dirtyMask[idx] = true
                            dirtyCount += 1
                        }
                    }
                }
            }
            if !config.exactPixelDiff {
                let (gh, th) = computeGridDHashLocked(base: base, width: w, height: h, stride: stride, cols: cCount, rows: rCount)
                newHash = gh
                newTiles = th
            }
        } else if config.exactPixelDiff && !mustKey && previousStride == stride && previousBGRA.count >= stride * h {
            previousBGRA.withUnsafeBufferPointer { prevBuf in
                guard let prev = prevBuf.baseAddress else { return }
                // Whole-frame fast skip (~0.08 ms on M1 via Darwin libplatform SIMD memcmp).
                if memcmp(base, prev, stride * h) == 0 {
                    dirtyCount = 0
                    return
                }
                for r in 0..<rCount {
                    let y0 = (r * h) / rCount
                    let y1 = ((r + 1) * h) / rCount
                    for c in 0..<cCount {
                        let x0 = (c * w) / cCount
                        let x1 = ((c + 1) * w) / cCount
                        let rowBytes = (x1 - x0) * 4
                        var changed = false
                        var y = y0
                        while y < y1 {
                            let off = y * stride + x0 * 4
                            if memcmp(base.advanced(by: off), prev.advanced(by: off), rowBytes) != 0 {
                                changed = true
                                break
                            }
                            y += 1
                        }
                        if changed {
                            dirtyMask[r * cCount + c] = true
                            dirtyCount += 1
                        }
                    }
                }
            }
            if dirtyCount == 0 {
                return nil
            }
        } else if !config.exactPixelDiff {
            let (gh, th) = computeGridDHashLocked(base: base, width: w, height: h, stride: stride, cols: cCount, rows: rCount)
            newHash = gh
            newTiles = th
            if !mustKey, let prevTiles = previousTiles, prevTiles.count == totalTiles {
                for i in 0..<totalTiles {
                    let dist = (th[i] ^ prevTiles[i]).nonzeroBitCount
                    if dist >= config.tileHammingThreshold {
                        dirtyMask[i] = true
                        dirtyCount += 1
                    }
                }
                let globalHamming = previousHash.map { ($0 ^ gh).nonzeroBitCount } ?? 64
                if dirtyCount == 0 && globalHamming <= config.globalHammingThreshold {
                    return nil
                }
            }
        }

        let maxDirtyForPatch = max(1, Int(Double(totalTiles) * config.fullFrameThresholdRatio))
        let needsFull = mustKey || dirtyCount > maxDirtyForPatch || dirtyCount == 0

        if needsFull {
            let subsamp = resolveSubsampling(base: base, x0: 0, y0: 0, tw: w, th: h, stride: stride)
            guard let jpegData = encodeRegionLocked(
                base: base, x0: 0, y0: 0, tw: w, th: h, stride: stride,
                quality: baseQuality, subsampling: subsamp, isFullFrame: true
            ) else {
                return nil
            }
            previousHash = newHash
            previousTiles = newTiles
            lastWidth = w
            lastHeight = h
            forceNextKeyframe = false
            if config.exactPixelDiff {
                snapshotPreviousFullLocked(base: base, height: h, stride: stride)
            }

            var out = Data(capacity: 7 + jpegData.count)
            out.append(RemoteBinaryType.fullJPEG.rawValue)
            out.appendBE(UInt16(clamping: w))
            out.appendBE(UInt16(clamping: h))
            out.appendBE(nextSeq)
            out.append(jpegData)
            return out
        }

        let mergedRects = config.coalesceTiles
            ? coalesceDirtyMask(cols: cCount, rows: rCount)
            : uncoalescedDirtyMask(cols: cCount, rows: rCount)

        // Protocol header uses UInt8 tile count (max 255). If exceeded, fall back to full frame.
        if mergedRects.count > 255 {
            let subsamp = resolveSubsampling(base: base, x0: 0, y0: 0, tw: w, th: h, stride: stride)
            guard let jpegData = encodeRegionLocked(
                base: base, x0: 0, y0: 0, tw: w, th: h, stride: stride,
                quality: baseQuality, subsampling: subsamp, isFullFrame: true
            ) else { return nil }
            previousHash = newHash
            previousTiles = newTiles
            lastWidth = w
            lastHeight = h
            forceNextKeyframe = false
            if config.exactPixelDiff {
                snapshotPreviousFullLocked(base: base, height: h, stride: stride)
            }
            var out = Data(capacity: 7 + jpegData.count)
            out.append(RemoteBinaryType.fullJPEG.rawValue)
            out.appendBE(UInt16(clamping: w))
            out.appendBE(UInt16(clamping: h))
            out.appendBE(nextSeq)
            out.append(jpegData)
            return out
        }

        packetScratch.removeAll(keepingCapacity: true)
        packetScratch.append(RemoteBinaryType.tilePatch.rawValue)
        packetScratch.appendBE(nextSeq)
        packetScratch.append(0) // placeholder for tile count

        var writtenCount = 0
        for gr in mergedRects {
            let x0 = (gr.c0 * w) / cCount
            let y0 = (gr.r0 * h) / rCount
            let x1 = (gr.c1 * w) / cCount
            let y1 = (gr.r1 * h) / rCount
            let tw = max(1, x1 - x0)
            let th = max(1, y1 - y0)
            let subsamp = resolveSubsampling(base: base, x0: x0, y0: y0, tw: tw, th: th, stride: stride)

            if config.useFastJPEG {
                let opts = FastJPEGEncoder.Options(
                    quality: tileQuality,
                    subsampling: subsamp,
                    optimizeCoding: config.optimizeCoding,
                    threads: 1,
                    omitJFIF: config.omitJFIF,
                    customQTableLuma: config.customQTableLuma,
                    customQTableChroma: config.customQTableChroma
                )
                let tilePtr = base.advanced(by: y0 * stride + x0 * 4)
                let ok: Bool? = jpeg.withEncodedRaw(
                    baseAddress: tilePtr,
                    width: tw,
                    height: th,
                    stride: stride,
                    pixelFormat: .bgra,
                    options: opts
                ) { raw in
                    packetScratch.appendBE(UInt16(clamping: x0))
                    packetScratch.appendBE(UInt16(clamping: y0))
                    packetScratch.appendBE(UInt16(clamping: tw))
                    packetScratch.appendBE(UInt16(clamping: th))
                    packetScratch.appendBE(UInt32(clamping: raw.count))
                    if let p = raw.baseAddress {
                        packetScratch.append(p.assumingMemoryBound(to: UInt8.self), count: raw.count)
                    }
                    return true
                }
                if ok == true { writtenCount += 1 }
            } else if let data = encodeRegionLocked(
                base: base, x0: x0, y0: y0, tw: tw, th: th, stride: stride,
                quality: tileQuality, subsampling: subsamp, isFullFrame: false
            ) {
                packetScratch.appendBE(UInt16(clamping: x0))
                packetScratch.appendBE(UInt16(clamping: y0))
                packetScratch.appendBE(UInt16(clamping: tw))
                packetScratch.appendBE(UInt16(clamping: th))
                packetScratch.appendBE(UInt32(clamping: data.count))
                packetScratch.append(data)
                writtenCount += 1
            }
        }

        guard writtenCount > 0 else { return nil }
        packetScratch[3] = UInt8(clamping: writtenCount)

        previousHash = newHash
        previousTiles = newTiles
        lastWidth = w
        lastHeight = h
        forceNextKeyframe = false
        if config.exactPixelDiff {
            if previousStride != stride || previousBGRA.count < stride * h {
                snapshotPreviousFullLocked(base: base, height: h, stride: stride)
            } else {
                previousBGRA.withUnsafeMutableBufferPointer { prevBuf in
                    guard let prev = prevBuf.baseAddress else { return }
                    for gr in mergedRects {
                        let x0 = (gr.c0 * w) / cCount
                        let y0 = (gr.r0 * h) / rCount
                        let x1 = (gr.c1 * w) / cCount
                        let y1 = (gr.r1 * h) / rCount
                        let rowBytes = (x1 - x0) * 4
                        var y = y0
                        while y < y1 {
                            let off = y * stride + x0 * 4
                            memcpy(prev.advanced(by: off), base.advanced(by: off), rowBytes)
                            y += 1
                        }
                    }
                }
            }
        }
        return Data(packetScratch)
    }

    private func snapshotPreviousFullLocked(base: UnsafePointer<UInt8>, height h: Int, stride: Int) {
        let bytes = stride * h
        if previousBGRA.count < bytes {
            previousBGRA = [UInt8](repeating: 0, count: bytes)
        }
        previousBGRA.withUnsafeMutableBufferPointer { dst in
            if let p = dst.baseAddress {
                memcpy(p, base, bytes)
            }
        }
        previousStride = stride
    }

    private func encodeRegionLocked(
        base: UnsafePointer<UInt8>,
        x0: Int,
        y0: Int,
        tw: Int,
        th: Int,
        stride: Int,
        quality: Int,
        subsampling: FastJPEGEncoder.Subsampling,
        isFullFrame: Bool
    ) -> Data? {
        if config.useFastJPEG {
            let opts = FastJPEGEncoder.Options(
                quality: quality,
                subsampling: subsampling,
                optimizeCoding: config.optimizeCoding,
                threads: isFullFrame ? config.threads : 1,
                omitJFIF: config.omitJFIF,
                customQTableLuma: config.customQTableLuma,
                customQTableChroma: config.customQTableChroma
            )
            let tilePtr = base.advanced(by: y0 * stride + x0 * 4)
            return jpeg.encodeRaw(
                baseAddress: tilePtr,
                width: tw,
                height: th,
                stride: stride,
                pixelFormat: .bgra,
                options: opts
            )
        }
        // Legacy ImageIO fallback (used only when `useFastJPEG == false` for A/B benchmarks).
        let tilePtr = UnsafeMutableRawPointer(mutating: base.advanced(by: y0 * stride + x0 * 4))
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        guard let ctx = CGContext(
            data: tilePtr,
            width: tw,
            height: th,
            bitsPerComponent: 8,
            bytesPerRow: stride,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ), let img = ctx.makeImage() else {
            return nil
        }
        return try? ScreenCapturer.encodeJPEGRawImageIO(image: img, quality: Double(quality) / 100.0)
    }

    private func resolveSubsampling(
        base: UnsafePointer<UInt8>,
        x0: Int,
        y0: Int,
        tw: Int,
        th: Int,
        stride: Int
    ) -> FastJPEGEncoder.Subsampling {
        switch config.subsampling {
        case "444": return .yuv444
        case "422": return .yuv422
        case "gray": return .gray
        case "auto":
            guard tw >= 8, th >= 8 else { return .yuv420 }
            let step = 4
            var gradSum = 0
            var samples = 0
            var y = y0
            let yEnd = y0 + th - step
            let xEnd = x0 + tw - step
            while y < yEnd {
                let row0 = base.advanced(by: y * stride)
                let row1 = base.advanced(by: (y + step) * stride)
                var x = x0
                while x < xEnd {
                    let o0 = x * 4
                    let o1 = (x + step) * 4
                    let l00 = (Int(row0[o0 + 2]) * 77 + Int(row0[o0 + 1]) * 150 + Int(row0[o0]) * 29) >> 8
                    let l01 = (Int(row0[o1 + 2]) * 77 + Int(row0[o1 + 1]) * 150 + Int(row0[o1]) * 29) >> 8
                    let l10 = (Int(row1[o0 + 2]) * 77 + Int(row1[o0 + 1]) * 150 + Int(row1[o0]) * 29) >> 8
                    gradSum += abs(l00 - l01) + abs(l00 - l10)
                    samples += 1
                    x += step
                }
                y += step
            }
            let meanGrad = samples > 0 ? Double(gradSum) / Double(samples) : 0
            return meanGrad >= config.autoTextEdgeThreshold ? .yuv444 : .yuv420
        default:
            return .yuv420
        }
    }

    private func computeGridDHashLocked(
        base: UnsafePointer<UInt8>,
        width w: Int,
        height h: Int,
        stride: Int,
        cols: Int,
        rows: Int
    ) -> (UInt64, [UInt64]) {
        let thumbW = cols * 9
        let thumbH = rows * 8
        let thumbCount = thumbW * thumbH
        if grayThumb.count < thumbCount {
            grayThumb = [UInt8](repeating: 0, count: thumbCount)
        }

        // Fast 2×2-averaged luma sample straight from BGRA (no CGContext allocation).
        grayThumb.withUnsafeMutableBufferPointer { dst in
            guard let out = dst.baseAddress else { return }
            let maxX = max(0, w - 1)
            let maxY = max(0, h - 1)
            for ty in 0..<thumbH {
                let sy0 = min(maxY, (ty * h) / thumbH)
                let sy1 = min(maxY, sy0 + max(1, h / (thumbH * 2)))
                let r0 = base.advanced(by: sy0 * stride)
                let r1 = base.advanced(by: sy1 * stride)
                let outRow = ty * thumbW
                for tx in 0..<thumbW {
                    let sx0 = min(maxX, (tx * w) / thumbW)
                    let sx1 = min(maxX, sx0 + max(1, w / (thumbW * 2)))
                    let o0 = sx0 * 4
                    let o1 = sx1 * 4
                    let b = Int(r0[o0]) + Int(r0[o1]) + Int(r1[o0]) + Int(r1[o1])
                    let g = Int(r0[o0 + 1]) + Int(r0[o1 + 1]) + Int(r1[o0 + 1]) + Int(r1[o1 + 1])
                    let r = Int(r0[o0 + 2]) + Int(r0[o1 + 2]) + Int(r1[o0 + 2]) + Int(r1[o1 + 2])
                    out[outRow + tx] = UInt8(clamping: (r * 77 + g * 150 + b * 29) >> 10)
                }
            }
        }

        var tiles = [UInt64](repeating: 0, count: cols * rows)
        grayThumb.withUnsafeBufferPointer { src in
            guard let g = src.baseAddress else { return }
            for r in 0..<rows {
                for c in 0..<cols {
                    var hash: UInt64 = 0
                    var bit: UInt64 = 1
                    let baseX = c * 9
                    let baseY = r * 8
                    for y in 0..<8 {
                        let rowOff = (baseY + y) * thumbW + baseX
                        for x in 0..<8 {
                            if g[rowOff + x] > g[rowOff + x + 1] {
                                hash |= bit
                            }
                            bit &<<= 1
                        }
                    }
                    tiles[r * cols + c] = hash
                }
            }
        }

        var globalHash: UInt64 = 0
        var gBit: UInt64 = 1
        grayThumb.withUnsafeBufferPointer { src in
            guard let g = src.baseAddress else { return }
            for y in 0..<8 {
                let sy = (y * thumbH) / 8
                for x in 0..<8 {
                    let sx0 = (x * thumbW) / 9
                    let sx1 = ((x + 1) * thumbW) / 9
                    if g[sy * thumbW + sx0] > g[sy * thumbW + sx1] {
                        globalHash |= gBit
                    }
                    gBit &<<= 1
                }
            }
        }
        return (globalHash, tiles)
    }

    private func uncoalescedDirtyMask(cols: Int, rows: Int) -> [GridRect] {
        var rects: [GridRect] = []
        for r in 0..<rows {
            for c in 0..<cols where dirtyMask[r * cols + c] {
                rects.append(GridRect(c0: c, r0: r, c1: c + 1, r1: r + 1))
            }
        }
        return rects
    }

    /// Merges adjacent horizontal dirty runs, then merges matching-span vertical runs.
    /// Eliminates redundant per-tile JPEG headers (~600 B each) on contiguous UI edits.
    private func coalesceDirtyMask(cols: Int, rows: Int) -> [GridRect] {
        var horiz: [GridRect] = []
        for r in 0..<rows {
            var c = 0
            while c < cols {
                if dirtyMask[r * cols + c] {
                    let start = c
                    while c < cols && dirtyMask[r * cols + c] { c += 1 }
                    horiz.append(GridRect(c0: start, r0: r, c1: c, r1: r + 1))
                } else {
                    c += 1
                }
            }
        }
        var merged: [GridRect] = []
        for rect in horiz {
            if let idx = merged.lastIndex(where: { $0.c0 == rect.c0 && $0.c1 == rect.c1 && $0.r1 == rect.r0 }) {
                merged[idx].r1 = rect.r1
            } else {
                merged.append(rect)
            }
        }
        return merged
    }

    private static func scaledDimensions(width: Int, height: Int, maxWidth: Int) -> (Int, Int) {
        guard width > maxWidth else { return (width, height) }
        let ratio = Double(maxWidth) / Double(width)
        let targetW = max(2, maxWidth - (maxWidth % 2))
        let rawH = max(2, Int((Double(height) * ratio).rounded()))
        let targetH = max(2, rawH - (rawH % 2))
        return (targetW, targetH)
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
