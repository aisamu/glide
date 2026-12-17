import CFastJPEG
import CoreGraphics
import CoreVideo
import Foundation

/// Safe, reusable Swift 6 wrapper around vendored `fastlibjpeg` (`CFastJPEG`).
/// Keeps a persistent `fjpeg_ctx_t` and reusable output buffer so hot-path encoding
/// performs zero per-frame `malloc`s.
public final class FastJPEGEncoder: @unchecked Sendable {
    public enum Subsampling: String, Codable, Sendable {
        case yuv420 = "420"
        case yuv422 = "422"
        case yuv444 = "444"
        case gray = "gray"

        var cValue: fjpeg_subsamp_t {
            switch self {
            case .yuv420: return FJPEG_SUBSAMP_420
            case .yuv422: return FJPEG_SUBSAMP_422
            case .yuv444: return FJPEG_SUBSAMP_444
            case .gray: return FJPEG_SUBSAMP_GRAY
            }
        }
    }

    public enum PixelFormat: Sendable {
        case rgb24
        case bgr24
        case rgba
        case bgra
        case gray8

        var cValue: fjpeg_pixfmt_t {
            switch self {
            case .rgb24: return FJPEG_PIXFMT_RGB24
            case .bgr24: return FJPEG_PIXFMT_BGR24
            case .rgba: return FJPEG_PIXFMT_RGBA
            case .bgra: return FJPEG_PIXFMT_BGRA
            case .gray8: return FJPEG_PIXFMT_GRAY8
            }
        }

        var bytesPerPixel: Int {
            switch self {
            case .rgb24, .bgr24: return 3
            case .rgba, .bgra: return 4
            case .gray8: return 1
            }
        }
    }

    public struct Options: Sendable {
        public var quality: Int
        public var subsampling: Subsampling
        public var optimizeCoding: Bool
        public var threads: Int
        public var omitJFIF: Bool
        public var customQTableLuma: [UInt8]?
        public var customQTableChroma: [UInt8]?

        public init(
            quality: Int = 68,
            subsampling: Subsampling = .yuv420,
            optimizeCoding: Bool = true,
            threads: Int = 1,
            omitJFIF: Bool = false,
            customQTableLuma: [UInt8]? = nil,
            customQTableChroma: [UInt8]? = nil
        ) {
            self.quality = max(1, min(100, quality))
            self.subsampling = subsampling
            self.optimizeCoding = optimizeCoding
            self.threads = max(1, threads)
            self.omitJFIF = omitJFIF
            self.customQTableLuma = customQTableLuma
            self.customQTableChroma = customQTableChroma
        }
    }

    public static let shared = FastJPEGEncoder()

    /// Name of the active SIMD backend selected at runtime (e.g. `neon`, `avx512`, `avx2`, `scalar`).
    public static var activeISA: String {
        String(cString: fjpeg_isa_name(fjpeg_best_isa()))
    }

    private let lock = NSLock()
    private var ctx: OpaquePointer?
    private var outBuffer: [UInt8] = []
    private var scratchBGRA: [UInt8] = []

    public init() {
        self.ctx = fjpeg_ctx_create()
    }

    deinit {
        if let ctx {
            fjpeg_ctx_destroy(ctx)
        }
    }

    /// Encodes packed 8-bit pixels (with arbitrary padded `stride`) directly into `Data`.
    public func encodeRaw(
        baseAddress: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        stride: Int,
        pixelFormat: PixelFormat = .bgra,
        options: Options = Options()
    ) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard let count = encodeLocked(
            baseAddress: baseAddress,
            width: width,
            height: height,
            stride: stride,
            pixelFormat: pixelFormat,
            options: options
        ) else {
            return nil
        }
        return outBuffer.withUnsafeBytes { ptr in
            Data(bytes: ptr.baseAddress!, count: count)
        }
    }

    /// Encodes packed pixels into the internal scratch buffer and passes the slice to `body`
    /// with zero intermediate `Data` allocation.
    public func withEncodedRaw<R>(
        baseAddress: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        stride: Int,
        pixelFormat: PixelFormat = .bgra,
        options: Options = Options(),
        _ body: (UnsafeRawBufferPointer) -> R
    ) -> R? {
        lock.lock()
        defer { lock.unlock() }
        guard let count = encodeLocked(
            baseAddress: baseAddress,
            width: width,
            height: height,
            stride: stride,
            pixelFormat: pixelFormat,
            options: options
        ) else {
            return nil
        }
        return outBuffer.withUnsafeBytes { ptr in
            body(UnsafeRawBufferPointer(start: ptr.baseAddress, count: count))
        }
    }

    /// Encodes a `32BGRA` or `32RGBA` `CVPixelBuffer` directly without creating a `CGImage`.
    public func encodePixelBuffer(
        _ pixelBuffer: CVPixelBuffer,
        options: Options = Options()
    ) -> Data? {
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let pixfmt: PixelFormat
        switch fmt {
        case kCVPixelFormatType_32BGRA: pixfmt = .bgra
        case kCVPixelFormatType_32RGBA: pixfmt = .rgba
        default: return nil
        }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        guard w > 0, h > 0 else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        return encodeRaw(
            baseAddress: base.assumingMemoryBound(to: UInt8.self),
            width: w,
            height: h,
            stride: stride,
            pixelFormat: pixfmt,
            options: options
        )
    }

    /// Encodes a `CGImage` by rasterizing into a reusable 32-bit BGRA scratch buffer.
    public func encodeCGImage(
        _ image: CGImage,
        options: Options = Options()
    ) -> Data? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }
        let stride = ((w * 4) + 63) & ~63
        let needed = stride * h

        lock.lock()
        defer { lock.unlock() }
        if scratchBGRA.count < needed {
            scratchBGRA = [UInt8](repeating: 0, count: needed)
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        let drawn = scratchBGRA.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let cgCtx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: stride,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else { return false }
            cgCtx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        let count: Int? = scratchBGRA.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return nil }
            return encodeLocked(
                baseAddress: base,
                width: w,
                height: h,
                stride: stride,
                pixelFormat: .bgra,
                options: options
            )
        }
        guard let count else { return nil }
        return outBuffer.withUnsafeBytes { ptr in
            Data(bytes: ptr.baseAddress!, count: count)
        }
    }

    private func encodeLocked(
        baseAddress: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        stride: Int,
        pixelFormat: PixelFormat,
        options: Options
    ) -> Int? {
        guard width >= 1, height >= 1,
              width <= Int(FJPEG_MAX_DIMENSION),
              height <= Int(FJPEG_MAX_DIMENSION) else { return nil }
        let minStride = width * pixelFormat.bytesPerPixel
        let effectiveStride = stride == 0 ? minStride : stride
        guard effectiveStride >= minStride else { return nil }

        if ctx == nil {
            ctx = fjpeg_ctx_create()
        }
        guard let ctx else { return nil }

        var params = fjpeg_params_t()
        fjpeg_default_params(&params)
        params.quality = Int32(max(1, min(100, options.quality)))
        params.subsamp = options.subsampling.cValue
        params.optimize_coding = options.optimizeCoding ? 1 : 0
        params.threads = Int32(max(1, options.threads))
        params.isa = FJPEG_ISA_AUTO
        params.pixfmt = pixelFormat.cValue
        params.omit_jfif = options.omitJFIF ? 1 : 0

        let recCap = fjpeg_max_output_size(Int32(width), Int32(height), params.subsamp)
        guard recCap > 0 else { return nil }
        if outBuffer.count < recCap {
            outBuffer = [UInt8](repeating: 0, count: recCap)
        }

        let hasCustomLuma = options.customQTableLuma?.count == 64
        let hasCustomChroma = options.customQTableChroma?.count == 64

        func invokeEncode(lumaPtr: UnsafePointer<UInt8>?, chromaPtr: UnsafePointer<UInt8>?) -> Int? {
            var p = params
            p.custom_qtable_luma = lumaPtr
            p.custom_qtable_chroma = chromaPtr
            var attempt = 0
            while attempt < 3 {
                var outSize: Int = 0
                let cap = outBuffer.count
                let rc: Int32 = outBuffer.withUnsafeMutableBufferPointer { dst in
                    fjpeg_encode(
                        ctx,
                        baseAddress,
                        Int32(width),
                        Int32(height),
                        Int32(effectiveStride),
                        &p,
                        dst.baseAddress,
                        cap,
                        &outSize
                    )
                }
                if rc == 0 {
                    return outSize
                }
                if rc == -4 {
                    outBuffer = [UInt8](repeating: 0, count: max(cap * 2, cap + 65_536))
                    attempt += 1
                    continue
                }
                return nil
            }
            return nil
        }

        if hasCustomLuma, let luma = options.customQTableLuma {
            if hasCustomChroma, let chroma = options.customQTableChroma {
                return luma.withUnsafeBufferPointer { lp in
                    chroma.withUnsafeBufferPointer { cp in
                        invokeEncode(lumaPtr: lp.baseAddress, chromaPtr: cp.baseAddress)
                    }
                }
            }
            return luma.withUnsafeBufferPointer { lp in
                invokeEncode(lumaPtr: lp.baseAddress, chromaPtr: nil)
            }
        }
        if hasCustomChroma, let chroma = options.customQTableChroma {
            return chroma.withUnsafeBufferPointer { cp in
                invokeEncode(lumaPtr: nil, chromaPtr: cp.baseAddress)
            }
        }
        return invokeEncode(lumaPtr: nil, chromaPtr: nil)
    }
}
