import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public enum RemoteVideoCodec: UInt8, Sendable {
    case h264 = 1
    case hevc = 2

    public var cmCodecType: CMVideoCodecType {
        switch self {
        case .h264: return kCMVideoCodecType_H264
        case .hevc: return kCMVideoCodecType_HEVC
        }
    }
}

/// Tier-2 mirror encoder: hardware-accelerated H.264/HEVC via Apple Silicon's VideoToolbox media engine.
/// Emits AVCC/HVCC decoder config (`0x03`) and raw length-prefixed access units (`0x04`) for sub-100 ms
/// WebCodecs `VideoDecoder` playback straight onto the Safari PWA `<canvas>`.
/// Only encodes when `encode()` is called on a damaged `SCStream` frame (0 fps / 0 bytes/sec when idle).
public final class VideoToolboxEncoder: @unchecked Sendable {
    public typealias PacketHandler = @Sendable (Data) -> Void

    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var width: Int32 = 0
    private var height: Int32 = 0
    private var codec: RemoteVideoCodec = .h264
    private var lastConfigAtom: Data?
    private var lastConfigPacket: Data?
    private var forceNextKeyFrame = true
    private var startPTS: Double?
    private var onPacket: PacketHandler?

    public init() {}

    deinit {
        invalidate()
    }

    public func setPacketHandler(_ handler: PacketHandler?) {
        lock.withLock { onPacket = handler }
    }

    public func requestKeyframe() {
        lock.withLock { forceNextKeyFrame = true }
    }

    public func cachedConfigPacket() -> Data? {
        lock.withLock { lastConfigPacket }
    }

    public func configure(
        width: Int32,
        height: Int32,
        fps: Int32 = 30,
        bitrate: Int = 1_500_000,
        codec: RemoteVideoCodec = .h264
    ) -> Bool {
        let evenW = max(64, width - (width % 2))
        let evenH = max(64, height - (height % 2))

        let alreadySame: Bool = lock.withLock {
            session != nil && self.width == evenW && self.height == evenH && self.codec == codec
        }
        if alreadySame { return true }

        invalidate()

        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
        ]
        let srcAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
        ]

        var newSession: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: evenW,
            height: evenH,
            codecType: codec.cmCodecType,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: srcAttrs as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &newSession
        )
        guard status == noErr, let s = newSession else { return false }

        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: max(15, fps * 2)))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 3.0))
        if codec == .h264 {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Main_AutoLevel)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CAVLC)
        } else {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        }

        // Data rate limit (1.5x average over 1s window) prevents cellular spikes during full-screen scrolling.
        let bytesPerSec = max(125_000, Int(Double(bitrate) * 1.5 / 8.0))
        let limits: [NSNumber] = [NSNumber(value: bytesPerSec), NSNumber(value: 1)]
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)

        VTCompressionSessionPrepareToEncodeFrames(s)

        lock.withLock {
            session = s
            self.width = evenW
            self.height = evenH
            self.codec = codec
            lastConfigAtom = nil
            lastConfigPacket = nil
            forceNextKeyFrame = true
            startPTS = nil
        }
        return true
    }

    public func encode(pixelBuffer: CVPixelBuffer, pts: CMTime, maxWidth: Int32 = 1280, fps: Int32 = 30, bitrate: Int = 1_500_000, codec: RemoteVideoCodec = .h264) {
        let srcW = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let srcH = Int32(CVPixelBufferGetHeight(pixelBuffer))
        guard srcW > 0, srcH > 0 else { return }

        var targetW = min(srcW, max(64, maxWidth))
        var targetH = Int32((Double(srcH) * Double(targetW) / Double(srcW)).rounded())
        targetW -= targetW % 2
        targetH -= targetH % 2

        if !configure(width: targetW, height: targetH, fps: fps, bitrate: bitrate, codec: codec) {
            return
        }

        let (activeSession, forceKey): (VTCompressionSession?, Bool) = lock.withLock {
            let fk = forceNextKeyFrame
            forceNextKeyFrame = false
            return (session, fk)
        }
        guard let activeSession else { return }

        var props: [CFString: Any]? = nil
        if forceKey {
            props = [kVTEncodeFrameOptionKey_ForceKeyFrame: true]
        }

        var flagsOut = VTEncodeInfoFlags()
        _ = VTCompressionSessionEncodeFrame(
            activeSession,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: CMTime(value: 1, timescale: fps),
            frameProperties: props as CFDictionary?,
            infoFlagsOut: &flagsOut
        ) { [weak self] status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer, let self else { return }
            self.handleEncodedSample(sampleBuffer)
        }
    }

    public func flush() {
        let s = lock.withLock { session }
        if let s {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
        }
    }

    public func invalidate() {
        let old = lock.withLock { () -> VTCompressionSession? in
            let s = session
            session = nil
            lastConfigAtom = nil
            lastConfigPacket = nil
            return s
        }
        if let old {
            VTCompressionSessionInvalidate(old)
        }
    }

    private func handleEncodedSample(_ sampleBuffer: CMSampleBuffer) {
        guard let handler = lock.withLock({ onPacket }) else { return }
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        let isKey = !notSync

        let (curCodec, curW, curH, prevAtom) = lock.withLock { (codec, width, height, lastConfigAtom) }

        if isKey, let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
           let atom = Self.extractConfigAtom(from: desc, codec: curCodec),
           atom != prevAtom || prevAtom == nil {
            let codecStr = Self.buildWebCodecsString(from: atom, codec: curCodec)
            let codecUTF8 = Data(codecStr.utf8)
            var cfg = Data(capacity: 7 + codecUTF8.count + atom.count)
            cfg.append(RemoteBinaryType.videoConfig.rawValue)
            cfg.append(curCodec.rawValue)
            cfg.appendBE(UInt16(clamping: Int(curW)))
            cfg.appendBE(UInt16(clamping: Int(curH)))
            cfg.append(UInt8(clamping: codecUTF8.count))
            cfg.append(codecUTF8)
            cfg.append(atom)
            lock.withLock {
                lastConfigAtom = atom
                lastConfigPacket = cfg
            }
            handler(cfg)
        }

        var length = 0
        var totalLength = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: &length, totalLengthOut: &totalLength, dataPointerOut: &dataPtr) == kCMBlockBufferNoErr,
              totalLength > 0 else { return }

        var payload = Data(count: totalLength)
        let copyStatus = payload.withUnsafeMutableBytes { dst in
            CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: totalLength, destination: dst.baseAddress!)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        let ptsSec = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        let relMs: UInt32 = lock.withLock {
            if startPTS == nil || !ptsSec.isFinite {
                startPTS = ptsSec.isFinite ? ptsSec : 0
            }
            let diff = max(0, (ptsSec.isFinite ? ptsSec : 0) - (startPTS ?? 0))
            return UInt32(clamping: Int64((diff * 1000.0).rounded()))
        }

        var pkt = Data(capacity: 6 + payload.count)
        pkt.append(RemoteBinaryType.videoChunk.rawValue)
        pkt.append(isKey ? 0x01 : 0x00)
        pkt.appendBE(relMs)
        pkt.append(payload)
        handler(pkt)
    }

    private static func extractConfigAtom(from desc: CMFormatDescription, codec: RemoteVideoCodec) -> Data? {
        guard let exts = CMFormatDescriptionGetExtensions(desc) as? [String: Any],
              let atoms = exts["SampleDescriptionExtensionAtoms"] as? [String: Any] else { return nil }
        let key = codec == .h264 ? "avcC" : "hvcC"
        return atoms[key] as? Data
    }

    private static func buildWebCodecsString(from atom: Data, codec: RemoteVideoCodec) -> String {
        if codec == .h264, atom.count >= 4 {
            return String(format: "avc1.%02X%02X%02X", atom[1], atom[2], atom[3])
        }
        if codec == .hevc {
            return "hvc1.1.6.L93.B0"
        }
        return "avc1.4D401F"
    }
}
