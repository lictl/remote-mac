import AVFoundation

/// Remote system audio playback: incoming interleaved Float32 `AudioPacket`s are deinterleaved into
/// `AVAudioPCMBuffer`s and queued on an `AVAudioPlayerNode` for sequential playback.
///
/// Three robustness points (added after adversarial review):
/// 1) **Start-up jitter buffer**: start playing only once `startDelay` is buffered (≈ the 0.06s
///    presentation delay of video in PreviewView) → absorbs network jitter and keeps audio roughly
///    aligned with video shown 60ms late (no longer running ahead, lip sync doesn't drift).
/// 2) **Overload drop**: after a TCP stall, a burst of frames floods in; append-only scheduling would
///    ratchet latency up and never converge. Once queued duration exceeds `maxQueue`, flush and
///    rebuffer to absorb the one-way drift.
/// 3) **Reset on disconnect**: the old queue must be cleared before reconnecting, otherwise stale
///    audio blurts out + latency stacks up permanently (happens on the LAN too).
///
/// Threading: play() comes from the ClientConnection serial queue; scheduleBuffer's
/// completionHandler runs on an engine-internal thread, so `queuedFrames` is lock-protected (all
/// other state is accessed only on the conn queue).
final class AudioPlayer {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var format: AVAudioFormat?
    /// AAC decoder (lazily created/replaced per format when AAC packets arrive). Not used for PCM packets.
    private var codec: AACCodec?
    private var attached = false
    private var primed = false              // initial buffer filled and playback started (conn queue only)

    private var queuedFrames = 0            // frames queued but not yet played (cross-thread, lock-protected)
    private let lock = NSLock()

    /// Start-up buffer ≈ video PreviewView.bufferDelay (0.06s), keeping audio and video roughly in sync.
    private static let startDelay = 0.06
    /// Queue cap: exceeding it means drift is accumulating, so flush and rebuffer.
    private static let maxQueue = 0.25

    /// Plays one packet (AAC decode or direct PCM).
    func play(_ pkt: AudioPacket) {
        guard pkt.channels > 0, pkt.frameCount > 0,
              let fmt = ensureFormat(sampleRate: Double(pkt.sampleRate),
                                     channels: AVAudioChannelCount(pkt.channels)) else { return }

        let buffer: AVAudioPCMBuffer?
        switch pkt.codec {
        case .aac:
            if codec == nil || codec!.sampleRate != fmt.sampleRate || codec!.channels != fmt.channelCount {
                codec = AACCodec(sampleRate: fmt.sampleRate, channels: fmt.channelCount, interleavedInput: false)
            }
            buffer = codec?.decode(pkt.payload)
        case .pcmFloat32:
            buffer = makeBuffer(pkt, format: fmt)
        }
        guard let buffer, buffer.frameLength > 0 else { return }
        let rate = fmt.sampleRate
        let frames = Int(buffer.frameLength)   // use the real decoded frame count (AAC = 1024; PCM = frameCount)

        // Overload guard: backlog over threshold → flush and rebuffer (absorbs one-way latency drift from burst refills).
        lock.lock(); let queuedSec = Double(queuedFrames) / rate; lock.unlock()
        if queuedSec > AudioPlayer.maxQueue {
            player.stop()
            lock.lock(); queuedFrames = 0; lock.unlock()
            primed = false
        }

        lock.lock(); queuedFrames += frames; let nowSec = Double(queuedFrames) / rate; lock.unlock()
        player.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.queuedFrames = max(0, self.queuedFrames - frames); self.lock.unlock()
        }

        // Start only once startDelay is buffered; keep playing once started.
        if primed {
            if !player.isPlaying { player.play() }
        } else if nowSec >= AudioPlayer.startDelay {
            primed = true
            player.play()
        }
    }

    /// Call on disconnect/reconnect: clears the old queue to avoid stale audio + latency buildup. The next packet rebuffers before playing.
    func reset() {
        player.stop()
        lock.lock(); queuedFrames = 0; lock.unlock()
        primed = false
    }

    func stop() {
        player.stop()
        engine.stop()
    }

    /// Ensures the engine graph uses the target format; reuse if it does, rebuild if it changed (clearing the queue first).
    private func ensureFormat(sampleRate: Double, channels: AVAudioChannelCount) -> AVAudioFormat? {
        if let f = format, f.sampleRate == sampleRate, f.channelCount == channels { return f }
        guard let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                    channels: channels, interleaved: false) else { return nil }
        player.stop()                         // don't carry the old queue across formats
        lock.lock(); queuedFrames = 0; lock.unlock()
        primed = false
        if engine.isRunning { engine.stop() }
        if !attached { engine.attach(player); attached = true }
        engine.connect(player, to: engine.mainMixerNode, format: f)
        do { try engine.start() } catch {
            NSLog("[RemoteMac] Audio engine failed to start: \(error)")
            return nil
        }
        format = f
        return f
    }

    /// Interleaved Float32 Data (PCM packet) → non-interleaved AVAudioPCMBuffer.
    private func makeBuffer(_ pkt: AudioPacket, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frames = Int(pkt.frameCount), channels = Int(pkt.channels)
        guard pkt.payload.count == frames * channels * 4,
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let dst = buf.floatChannelData else { return nil }
        buf.frameLength = AVAudioFrameCount(frames)
        pkt.payload.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Float.self)
            for f in 0..<frames {
                let base = f * channels
                for c in 0..<channels { dst[c][f] = src[base + c] }
            }
        }
        return buf
    }
}
