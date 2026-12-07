import ScreenCaptureKit
import CoreMedia
import CoreVideo

struct CaptureSettings {
    var width: Int
    var height: Int
    var fps: Int
    var showsCursor: Bool
    /// Whether to also capture system audio (whatever the host is playing). Needs Screen Recording permission (no extra audio permission).
    var capturesAudio: Bool
    var audioSampleRate: Int
    var audioChannels: Int
    init(width: Int, height: Int, fps: Int = 60, showsCursor: Bool = true,
         capturesAudio: Bool = true, audioSampleRate: Int = 48000, audioChannels: Int = 2) {
        self.width = width; self.height = height; self.fps = fps; self.showsCursor = showsCursor
        self.capturesAudio = capturesAudio
        self.audioSampleRate = audioSampleRate
        self.audioChannels = audioChannels
    }
    func makeStreamConfiguration() -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = showsCursor
        config.queueDepth = 6
        if capturesAudio {
            config.capturesAudio = true
            config.sampleRate = audioSampleRate
            config.channelCount = audioChannels
            // Don't exclude this process's audio: sound from any app on the host must be sent.
            config.excludesCurrentProcessAudio = false
        }
        return config
    }
}
