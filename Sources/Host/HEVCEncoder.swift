import VideoToolbox
import CoreMedia

/// VideoToolbox HEVC hardware encoder wrapper.
///
/// Takes NV12 `CVPixelBuffer`s and outputs network-ready `VideoFramePacket`s (keyframes carry VPS/SPS/PPS).
/// Low-latency real-time profile: RealTime + frame reordering off, so each frame is emitted as soon
/// as it's encoded and PTS is monotonic.
final class HEVCEncoder {
    var onPacket: ((VideoFramePacket) -> Void)?

    /// Average bitrate (bps). 20Mbps by default on the LAN; for WAN, AppDelegate lowers it before setup (default 4Mbps) for cellular/limited uplinks.
    var bitRate: Int = 20_000_000
    /// Max keyframe interval (frames). Lower for WAN (e.g. 30) → faster recovery after drops/new joins (at a slightly higher bitrate).
    var maxKeyFrameInterval: Int = 120

    /// Session and its size. encode runs on the capture queue, stop/updateBitRate may run on the main
    /// thread → a lock guards property access (the session reference we take is retained by ARC, so no
    /// use-after-free; VT calls on an invalidated session just return an error code, they don't crash).
    private let sessionLock = NSLock()
    private var session: VTCompressionSession?
    private var sessionWidth = 0
    private var sessionHeight = 0

    func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime, forceKeyframe: Bool = false) {
        let w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer)
        sessionLock.lock()
        // Resolution changed (e.g. the host changed its display resolution) → old session size is wrong, rebuild.
        if let s = session, sessionWidth != w || sessionHeight != h {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(s)
            session = nil
            NSLog("[RemoteMac] Input size changed %dx%d → %dx%d, rebuilding encoder", sessionWidth, sessionHeight, w, h)
        }
        if session == nil { setup(width: w, height: h) }
        let session = self.session
        sessionLock.unlock()
        guard let session else { return }
        // Force a keyframe on idle resends: a newly joined client can decode a picture without waiting for the next keyframe.
        let frameProps: CFDictionary? = forceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
        VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
            duration: .invalid, frameProperties: frameProps, infoFlagsOut: nil
        ) { [weak self] status, _, sbuf in
            guard status == noErr, let sbuf, let self else { return }
            self.handleEncoded(sbuf)
        }
    }

    func stop() {
        sessionLock.lock()
        let s = session
        session = nil
        sessionLock.unlock()
        guard let s else { return }
        VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(s)
    }

    /// Changes bitrate **on the live session** (for adaptive bitrate, no session rebuild). Thread-safe (VTSessionSetProperty).
    func updateBitRate(_ bps: Int) {
        sessionLock.lock()
        bitRate = bps
        let session = self.session
        sessionLock.unlock()
        guard let session else { return }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bps as CFNumber)
        let cap = bps + bps / 2
        let limits = [cap / 8, 1] as CFArray
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
    }

    /// Call only while holding `sessionLock` (called from encode).
    private func setup(width: Int, height: Int) {
        var s: VTCompressionSession?
        // Low-latency rate control (EnableLowLatencyRateControl): Apple designed it for real-time/
        // conferencing; it greatly reduces encoder buffering and latency. Must go in
        // encoderSpecification at session creation.
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: kCFBooleanTrue as Any
        ]
        let createStatus = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_HEVC, encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard createStatus == noErr, let s else {
            NSLog("[RemoteMac] VTCompressionSessionCreate failed: \(createStatus)")
            return
        }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        // Two more items from Apple's recommended "ultra-low-latency conferencing/cloud gaming" setup: declare the real-time frame rate, and prefer encoding speed over quality.
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 60 as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        // Don't let the encoder hold frames: emit each frame as soon as it's encoded, removing pipeline-buffer latency.
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        // Real-time first: don't trade latency for power savings.
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaximizePowerEfficiency, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: maxKeyFrameInterval as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: bitRate as CFNumber)
        // At low WAN bitrates, hard-cap the data rate (so a burst keyframe doesn't momentarily swamp a narrow link).
        let cap = bitRate + bitRate / 2  // 1.5x headroom
        let limits = [cap / 8, 1] as CFArray   // [bytes/sec, 1-second window]
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s
        sessionWidth = width
        sessionHeight = height
        NSLog("[RemoteMac] Encoder ready %dx%d, low-latency rate control", width, height)
    }

    private func handleEncoded(_ sbuf: CMSampleBuffer) {
        guard let block = CMSampleBufferGetDataBuffer(sbuf) else { return }
        var lengthAtOffset = 0, totalLength = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength, dataPointerOut: &dataPtr) == noErr,
            let dataPtr, totalLength > 0 else { return }
        // A CMBlockBuffer may consist of several non-contiguous segments: dataPtr is only contiguous
        // for lengthAtOffset bytes. Reading totalLength from it would overrun → use the zero-copy
        // pointer only when the whole block is contiguous, otherwise copy the segments out.
        let nalData: Data
        if lengthAtOffset == totalLength {
            nalData = Data(bytes: dataPtr, count: totalLength)
        } else {
            var copied = Data(count: totalLength)
            let ok = copied.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: totalLength,
                                                  destination: base) == kCMBlockBufferNoErr
            }
            guard ok else { return }
            nalData = copied
        }

        let notSync = (CMSampleBufferGetSampleAttachmentsArray(sbuf, createIfNecessary: false) as? [[CFString: Any]])?
            .first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        let isKeyframe = !notSync

        var paramSets: [Data] = []
        if isKeyframe, let fmt = CMSampleBufferGetFormatDescription(sbuf) {
            var count = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    fmt, parameterSetIndex: i,
                    parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                    let ptr {
                    paramSets.append(Data(bytes: ptr, count: size))
                }
            }
        }
        let ptsMicros = Int64(CMSampleBufferGetPresentationTimeStamp(sbuf).seconds * 1_000_000)
        onPacket?(VideoFramePacket(pts: ptsMicros, isKeyframe: isKeyframe, parameterSets: paramSets, nalData: nalData))
    }
}
