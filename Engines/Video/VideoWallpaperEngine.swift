import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import QuartzCore

public enum VideoWallpaperError: Error, LocalizedError {
    case assetNotPlayable(URL)
    case noVideoTrack(URL)

    public var errorDescription: String? {
        switch self {
        case .assetNotPlayable(let url):
            return "Media file is not playable: \(url.lastPathComponent)"
        case .noVideoTrack(let url):
            return "Media file contains no video track: \(url.lastPathComponent)"
        }
    }
}

/// Hardware-decoded, gapless video wallpaper engine powered by `AVQueuePlayer` + `AVPlayerLooper` + `AVPlayerLayer`.
///
/// Efficiency choices:
/// - Uses modern async `AVAsset` loading APIs (`load(.isPlayable)`, `loadTracks(withMediaType:)`).
/// - Defaults `playerLayer.contentsScale = 1.0` (with an optional native Retina override).
/// - Disables audio `AVPlayerItemTrack`s (`isEnabled = false`) when muted so the audio decoder stays idle,
///   in addition to `player.isMuted = true`.
/// - Cleanly releases `AVPlayerLooper`, `AVQueuePlayer`, KVO tokens, and `AVPlayerLayer` on switch or extended pause.
@MainActor
public final class VideoWallpaperEngine: WallpaperEngine {
    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var playerLayer: AVPlayerLayer?
    private var asset: AVURLAsset?
    private var currentItemObservation: NSKeyValueObservation?
    private var itemStatusObservation: NSKeyValueObservation?

    private var isMuted: Bool = true
    private var volume: Float = 0.0
    private var targetRate: Float = 1.0
    private var isPaused: Bool = false

    public init() {}

    public func start(in hostLayer: CALayer, configuration: WallpaperRenderConfiguration) async throws {
        teardown()

        let url = configuration.mediaURL

        // Async modern AVAsset inspection off the main actor so non-Sendable AVAssetTrack never crosses actors.
        try await Self.validatePlayableVideo(at: url)

        // Guard against cancellation if the user switched wallpapers mid-load.
        try Task.checkCancellation()

        let urlAsset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        self.asset = urlAsset
        self.isMuted = configuration.isMuted
        self.volume = configuration.volume
        self.targetRate = max(0.1, configuration.playbackRate)
        self.isPaused = false

        let templateItem = AVPlayerItem(asset: urlAsset)
        templateItem.preferredForwardBufferDuration = 2.0

        let queuePlayer = AVQueuePlayer()
        // AVPlayerLooper requires `.advance` so each looped copy transitions seamlessly to the next.
        queuePlayer.actionAtItemEnd = .advance
        queuePlayer.preventsDisplaySleepDuringVideoPlayback = false
        queuePlayer.isMuted = configuration.isMuted
        queuePlayer.volume = configuration.isMuted ? 0.0 : configuration.volume

        let playerLooper = AVPlayerLooper(player: queuePlayer, templateItem: templateItem)

        let layer = AVPlayerLayer(player: queuePlayer)
        layer.frame = hostLayer.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer.isOpaque = true
        layer.backgroundColor = CGColor.black
        layer.videoGravity = Self.videoGravity(for: configuration.fillMode)
        layer.contentsScale = configuration.useNativeRetinaScale ? configuration.backingScaleFactor : 1.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hostLayer.addSublayer(layer)
        CATransaction.commit()

        self.player = queuePlayer
        self.looper = playerLooper
        self.playerLayer = layer

        // Keep audio tracks disabled on every looped item copy whenever muted, and ensure
        // playback starts reliably as soon as the first looped item is readyToPlay.
        applyAudioTrackState(to: queuePlayer)
        currentItemObservation = queuePlayer.observe(\.currentItem, options: [.initial, .new]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observeItemStatusIfNeeded(player.currentItem)
                self.applyAudioTrackState(to: player)
            }
        }

        queuePlayer.play()
        if targetRate != 1.0 {
            queuePlayer.rate = targetRate
        }
    }

    public func pause() {
        isPaused = true
        player?.pause()
    }

    public func resume(atRate rate: Float) {
        isPaused = false
        targetRate = max(0.1, rate)
        player?.playImmediately(atRate: targetRate)
    }

    public func setPlaybackRate(_ rate: Float) {
        targetRate = max(0.1, rate)
        guard !isPaused, let player else { return }
        player.rate = targetRate
    }

    public func setAudio(muted: Bool, volume: Float) {
        self.isMuted = muted
        self.volume = min(max(volume, 0.0), 1.0)
        guard let player else { return }
        player.isMuted = muted
        player.volume = muted ? 0.0 : self.volume
        applyAudioTrackState(to: player)
    }

    public func setFillMode(_ fillMode: WallpaperFillMode) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer?.videoGravity = Self.videoGravity(for: fillMode)
        CATransaction.commit()
    }

    public func setRetinaScale(useNativeRetinaScale: Bool, backingScaleFactor: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer?.contentsScale = useNativeRetinaScale ? backingScaleFactor : 1.0
        CATransaction.commit()
    }

    public func updateBounds(_ bounds: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer?.frame = bounds
        CATransaction.commit()
    }

    public func captureSnapshot() async -> CGImage? {
        guard let asset else { return nil }
        let currentTime = player?.currentTime() ?? .zero
        let validTime = currentTime.isValid && !currentTime.isIndefinite ? currentTime : .zero

        return await Task.detached(priority: .utility) {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)
            do {
                let (image, _) = try await generator.image(at: validTime)
                return image
            } catch {
                // Fallback to frame 0 if current timestamp fails.
                return try? await generator.image(at: .zero).image
            }
        }.value
    }

    public func teardown() {
        currentItemObservation?.invalidate()
        currentItemObservation = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil

        looper?.disableLooping()
        looper = nil

        player?.pause()
        player?.removeAllItems()
        player = nil

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer?.player = nil
        playerLayer?.removeFromSuperlayer()
        playerLayer = nil
        CATransaction.commit()

        asset = nil
    }

    private func observeItemStatusIfNeeded(_ item: AVPlayerItem?) {
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        guard let item else { return }
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            guard observedItem.status == .readyToPlay else { return }
            Task { @MainActor [weak self] in
                guard let self, let player = self.player else { return }
                self.applyAudioTrackState(to: player)
                if !self.isPaused && player.rate == 0 {
                    player.playImmediately(atRate: self.targetRate)
                }
            }
        }
    }

    /// Disables audio `AVPlayerItemTrack`s when muted so CoreMedia/AudioToolbox does not decode audio frames.
    private func applyAudioTrackState(to player: AVQueuePlayer) {
        let shouldEnableAudio = !isMuted
        for item in player.items() {
            for itemTrack in item.tracks {
                if itemTrack.assetTrack?.mediaType == .audio {
                    if itemTrack.isEnabled != shouldEnableAudio {
                        itemTrack.isEnabled = shouldEnableAudio
                    }
                }
            }
        }
    }

    private nonisolated static func validatePlayableVideo(at url: URL) async throws {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        let isPlayable = try await asset.load(.isPlayable)
        guard isPlayable else {
            throw VideoWallpaperError.assetNotPlayable(url)
        }
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard !videoTracks.isEmpty else {
            throw VideoWallpaperError.noVideoTrack(url)
        }
    }

    private static func videoGravity(for fillMode: WallpaperFillMode) -> AVLayerVideoGravity {
        switch fillMode {
        case .fill: return .resizeAspectFill
        case .fit: return .resizeAspect
        case .stretch: return .resize
        }
    }
}
