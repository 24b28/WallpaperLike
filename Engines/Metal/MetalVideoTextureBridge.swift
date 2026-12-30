import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Metal

/// Zero-copy video frame bridge feeding `MTLTexture` frames directly from hardware-decoded
/// `CVPixelBuffer`s via `AVPlayerItemVideoOutput` + `CVMetalTextureCacheCreateTextureFromImage`.
///
/// Periodically calls `CVMetalTextureCacheFlush` to keep GPU texture cache memory bounded over long uptime.
@MainActor
public final class MetalVideoTextureBridge {
    private let device: MTLDevice
    private var textureCache: CVMetalTextureCache?
    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var videoOutput: AVPlayerItemVideoOutput?
    private var currentItemObservation: NSKeyValueObservation?
    private var currentTexture: MTLTexture?
    private var currentCVTexture: CVMetalTexture?
    private var framesSinceFlush: Int = 0
    private var isMuted: Bool = true
    private var targetRate: Float = 1.0
    private var isPaused: Bool = false

    private let flushIntervalFrames: Int = 60

    public init(device: MTLDevice) {
        self.device = device
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        self.textureCache = cache
    }

    public func start(url: URL, rate: Float, muted: Bool, volume: Float) async throws {
        teardown()
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        self.textureCache = cache

        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        let isPlayable = try await asset.load(.isPlayable)
        guard isPlayable else {
            throw VideoWallpaperError.assetNotPlayable(url)
        }

        try Task.checkCancellation()

        self.isMuted = muted
        self.targetRate = max(0.1, rate)
        self.isPaused = false

        let pixelAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: pixelAttrs)
        self.videoOutput = output

        let templateItem = AVPlayerItem(asset: asset)
        templateItem.preferredForwardBufferDuration = 2.0

        let queuePlayer = AVQueuePlayer()
        queuePlayer.actionAtItemEnd = .advance
        queuePlayer.preventsDisplaySleepDuringVideoPlayback = false
        queuePlayer.isMuted = muted
        queuePlayer.volume = muted ? 0.0 : volume

        let playerLooper = AVPlayerLooper(player: queuePlayer, templateItem: templateItem)

        self.player = queuePlayer
        self.looper = playerLooper

        currentItemObservation = queuePlayer.observe(\.currentItem, options: [.initial, .new]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                guard let self, let item = player.currentItem, let output = self.videoOutput else { return }
                if !item.outputs.contains(output) {
                    item.add(output)
                }
                self.applyAudioTrackState(to: player)
            }
        }

        queuePlayer.play()
        if targetRate != 1.0 {
            queuePlayer.rate = targetRate
        }
    }

    /// Returns the latest zero-copy `MTLTexture` for the current display timestamp, if available.
    public func nextTexture(for hostTime: CFTimeInterval) -> MTLTexture? {
        guard let output = videoOutput, let cache = textureCache else {
            return currentTexture
        }

        let itemTime = output.itemTime(forHostTime: hostTime)
        guard itemTime.isValid, output.hasNewPixelBuffer(forItemTime: itemTime) else {
            return currentTexture
        }

        if let pixelBuffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) {
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            var cvTextureRef: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault,
                cache,
                pixelBuffer,
                nil,
                .bgra8Unorm,
                width,
                height,
                0,
                &cvTextureRef
            )
            if status == kCVReturnSuccess, let cvTex = cvTextureRef, let mtlTex = CVMetalTextureGetTexture(cvTex) {
                currentCVTexture = cvTex
                currentTexture = mtlTex
            }
        }

        framesSinceFlush += 1
        if framesSinceFlush >= flushIntervalFrames {
            framesSinceFlush = 0
            CVMetalTextureCacheFlush(cache, 0)
        }

        return currentTexture
    }

    public func pause() {
        isPaused = true
        player?.pause()
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    public func resume(atRate rate: Float) {
        isPaused = false
        targetRate = max(0.1, rate)
        player?.playImmediately(atRate: targetRate)
    }

    public func setPlaybackRate(_ rate: Float) {
        targetRate = max(0.1, rate)
        guard !isPaused else { return }
        player?.rate = targetRate
    }

    public func setAudio(muted: Bool, volume: Float) {
        isMuted = muted
        guard let player else { return }
        player.isMuted = muted
        player.volume = muted ? 0.0 : volume
        applyAudioTrackState(to: player)
    }

    public func teardown() {
        currentItemObservation?.invalidate()
        currentItemObservation = nil
        looper?.disableLooping()
        looper = nil
        player?.pause()
        player?.removeAllItems()
        player = nil
        videoOutput = nil
        currentTexture = nil
        currentCVTexture = nil
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
        textureCache = nil
    }

    private func applyAudioTrackState(to player: AVQueuePlayer) {
        let shouldEnable = !isMuted
        for item in player.items() {
            for track in item.tracks where track.assetTrack?.mediaType == .audio {
                if track.isEnabled != shouldEnable {
                    track.isEnabled = shouldEnable
                }
            }
        }
    }
}
