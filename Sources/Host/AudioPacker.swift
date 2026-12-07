import AVFoundation
import CoreMedia

/// Packs SCStream's audio `CMSampleBuffer`s into network-ready `AudioPacket`s.
///
/// **AAC** by default (~128kbps, saves WAN bandwidth); `useAAC=false` falls back to
/// **uncompressed interleaved Float32** (LAN/fallback, the historical and most stable path).
/// One audio CMSampleBuffer can encode to 0..N AAC packets (1024 samples each), hence the array.
///
/// ⚠️ PCM extraction assumes no layout: SCStream usually delivers **non-interleaved (planar)
/// Float32**, but some machines/OS versions deliver **interleaved**. Branch on
/// `format.isInterleaved` (indexing chans[1] on an interleaved buffer goes out of bounds and
/// crackles or crashes). Non-Float32 is logged and dropped (helps diagnose silence on real hardware).
///
/// Stateful (the AAC encoder holds trailing samples across frames); called only on the serial
/// audio capture queue, so no locking.
final class AudioPacker {
    private let useAAC: Bool
    private var codec: AACCodec?
    private var loggedFormat = false

    init(useAAC: Bool = true) { self.useAAC = useAAC }

    func pack(_ sb: CMSampleBuffer) -> [AudioPacket] {
        guard sb.isValid,
              let fmtDesc = CMSampleBufferGetFormatDescription(sb),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else {
            NSLog("[RemoteMac][Audio] pack failed: invalid sample or no format description")
            return []
        }
        let asbd = asbdPtr.pointee
        if !loggedFormat {
            loggedFormat = true
            NSLog("[RemoteMac][Audio] First frame ASBD: %.0fHz ch=%u bits=%u flags=0x%x codec=%@",
                  asbd.mSampleRate, asbd.mChannelsPerFrame, asbd.mBitsPerChannel, asbd.mFormatFlags,
                  useAAC ? "AAC" : "PCM")
        }
        let frames = Int(CMSampleBufferGetNumSamples(sb))
        let channels = Int(asbd.mChannelsPerFrame)
        guard frames > 0, channels > 0 else { return [] }

        let srcFormat = AVAudioFormat(cmAudioFormatDescription: fmtDesc)   // non-failable initializer
        guard let pcm = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: AVAudioFrameCount(frames)) else {
            NSLog("[RemoteMac][Audio] pack failed: could not create AVAudioPCMBuffer")
            return []
        }
        pcm.frameLength = AVAudioFrameCount(frames)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sb, at: 0, frameCount: Int32(frames), into: pcm.mutableAudioBufferList)
        guard status == noErr else {
            NSLog("[RemoteMac][Audio] pack failed: PCM copy status=%d", status)
            return []
        }
        guard srcFormat.commonFormat == .pcmFormatFloat32 else {
            NSLog("[RemoteMac][Audio] pack failed: not Float32 (commonFormat=%ld), dropping frame", srcFormat.commonFormat.rawValue)
            return []
        }

        let pts = Int64(CMSampleBufferGetPresentationTimeStamp(sb).seconds * 1_000_000)
        let rate = UInt32(asbd.mSampleRate.rounded())

        if useAAC {
            // Reuse or build an AAC encoder matching the current format (fed the captured PCM buffer directly).
            if codec == nil || codec!.sampleRate != srcFormat.sampleRate || codec!.channels != AVAudioChannelCount(channels) {
                codec = AACCodec(sampleRate: srcFormat.sampleRate,
                                   channels: AVAudioChannelCount(channels),
                                   interleavedInput: srcFormat.isInterleaved)
            }
            guard let codec else { return [] }
            return codec.encode(pcm).map {
                AudioPacket(pts: pts, sampleRate: rate, channels: UInt8(channels),
                            codec: .aac, frameCount: UInt32(AACCodec.framesPerPacket), payload: $0)
            }
        } else {
            guard let interleaved = AudioPacker.toInterleavedFloat32(pcm, channels: channels, frames: frames) else { return [] }
            return [AudioPacket(pts: pts, sampleRate: rate, channels: UInt8(channels),
                                codec: .pcmFloat32, frameCount: UInt32(frames), payload: interleaved)]
        }
    }

    /// Always produces interleaved Float32 Data, by layout: interleaved → copy as is; non-interleaved → interleave.
    private static func toInterleavedFloat32(_ buf: AVAudioPCMBuffer, channels: Int, frames: Int) -> Data? {
        let byteCount = frames * channels * 4
        if buf.format.isInterleaved {
            let abl = buf.audioBufferList.pointee
            guard abl.mNumberBuffers >= 1, let mData = abl.mBuffers.mData else {
                NSLog("[RemoteMac][Audio] Interleaved frame has no data pointer, dropping"); return nil
            }
            return Data(bytes: mData, count: min(byteCount, Int(abl.mBuffers.mDataByteSize)))
        } else {
            guard let chans = buf.floatChannelData else {
                NSLog("[RemoteMac][Audio] Non-interleaved but no floatChannelData, dropping"); return nil
            }
            var out = Data(count: byteCount)
            out.withUnsafeMutableBytes { raw in
                let dst = raw.bindMemory(to: Float.self)
                for f in 0..<frames {
                    let base = f * channels
                    for c in 0..<channels { dst[base + c] = chans[c][f] }
                }
            }
            return out
        }
    }
}
