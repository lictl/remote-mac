import AVFoundation

/// System audio **AAC-LC codec** (native macOS AVAudioConverter, no third-party dependencies).
/// The host encodes (Float32 PCM → AAC), the client decodes (AAC → Float32 PCM). Cuts ~3Mbps
/// uncompressed down to ~128kbps, leaving bandwidth for WAN video.
///
/// Contract: AAC-LC, **1024 samples per packet**; both ends build the AVAudioFormat from
/// **identical** parameters (sample rate/channels), so the decoder needs no magic cookie (the
/// AAC-LC configuration is fully determined by them). Lossy: a round trip is not bit-exact, but
/// sounds near-transparent. Priority: correct and stable over maximum compression.
///
/// Threads: encoding runs only on the host's (serial) audio capture queue; decoding only on the
/// client's (serial) connection queue. Each is single-threaded, so no locking.
final class AACCodec {
    let sampleRate: Double
    let channels: AVAudioChannelCount
    /// Samples per AAC packet (always 1024 for AAC-LC).
    static let framesPerPacket = 1024

    private let aacFormat: AVAudioFormat
    private let pcmInFormat: AVAudioFormat    // encoder input PCM format (host side, interleaved or not)
    private let pcmOutFormat: AVAudioFormat   // decoder output PCM format (client side, non-interleaved, for AudioPlayer)
    private let bitRate: Int

    private var encoder: AVAudioConverter?
    private var decoder: AVAudioConverter?

    init?(sampleRate: Double, channels: AVAudioChannelCount, interleavedInput: Bool, bitRate: Int = 128_000) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitRate = bitRate
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: UInt32(AACCodec.framesPerPacket), mBytesPerFrame: 0,
            mChannelsPerFrame: channels, mBitsPerChannel: 0, mReserved: 0)
        guard let aac = AVAudioFormat(streamDescription: &asbd),
              let pin = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                      channels: channels, interleaved: interleavedInput),
              let pout = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                       channels: channels, interleaved: false)
        else { return nil }
        self.aacFormat = aac
        self.pcmInFormat = pin
        self.pcmOutFormat = pout
    }

    // MARK: - Encode (host)

    /// Encodes one PCM buffer (format must match pcmInFormat from init). Returns 0..N AAC packets (1024 samples each).
    /// AVAudioConverter keeps state across calls: trailing samples short of 1024 are held and
    /// completed next time; the first call may return nothing due to priming, which is normal.
    func encode(_ pcm: AVAudioPCMBuffer) -> [Data] {
        if encoder == nil {
            encoder = AVAudioConverter(from: pcmInFormat, to: aacFormat)
            encoder?.bitRate = bitRate
        }
        guard let enc = encoder else { return [] }
        let maxPkt = enc.maximumOutputPacketSize > 0 ? enc.maximumOutputPacketSize : 1536
        let out = AVAudioCompressedBuffer(format: aacFormat, packetCapacity: 64, maximumPacketSize: maxPkt)
        var supplied = false
        var err: NSError?
        let status = enc.convert(to: out, error: &err) { _, outStatus in
            if supplied { outStatus.pointee = .noDataNow; return nil }
            supplied = true
            outStatus.pointee = .haveData
            return pcm
        }
        if status == .error { if let err { NSLog("[RemoteMac][Audio] AAC encode failed: \(err)") }; return [] }
        return extractPackets(out)
    }

    private func extractPackets(_ buf: AVAudioCompressedBuffer) -> [Data] {
        let count = Int(buf.packetCount)
        guard count > 0, let descs = buf.packetDescriptions else { return [] }
        let base = buf.data
        var packets: [Data] = []
        packets.reserveCapacity(count)
        for i in 0..<count {
            let d = descs[i]
            let size = Int(d.mDataByteSize)
            guard size > 0 else { continue }
            packets.append(Data(bytes: base.advanced(by: Int(d.mStartOffset)), count: size))
        }
        return packets
    }

    // MARK: - Decode (client)

    /// Decodes one AAC packet → non-interleaved Float32 PCM buffer (for AudioPlayer). Returns nil on failure or empty output.
    func decode(_ aac: Data) -> AVAudioPCMBuffer? {
        guard !aac.isEmpty else { return nil }
        if decoder == nil { decoder = AVAudioConverter(from: aacFormat, to: pcmOutFormat) }
        guard let dec = decoder else { return nil }
        let comp = AVAudioCompressedBuffer(format: aacFormat, packetCapacity: 1, maximumPacketSize: aac.count)
        comp.byteLength = UInt32(aac.count)
        comp.packetCount = 1
        aac.withUnsafeBytes { src in
            if let b = src.baseAddress { memcpy(comp.data, b, aac.count) }
        }
        // packetDescriptions must be non-nil for the decoder to parse packets correctly (with ?. it
        // failed silently = no sound), so guard hard.
        guard let descs = comp.packetDescriptions else { return nil }
        descs.pointee = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(aac.count))
        guard let outPCM = AVAudioPCMBuffer(pcmFormat: pcmOutFormat,
                                            frameCapacity: AVAudioFrameCount(AACCodec.framesPerPacket)) else { return nil }
        var supplied = false
        var err: NSError?
        let status = dec.convert(to: outPCM, error: &err) { _, outStatus in
            if supplied { outStatus.pointee = .noDataNow; return nil }
            supplied = true
            outStatus.pointee = .haveData
            return comp
        }
        if status == .error { if let err { NSLog("[RemoteMac][Audio] AAC decode failed: \(err)") }; return nil }
        return outPCM.frameLength > 0 ? outPCM : nil
    }
}
