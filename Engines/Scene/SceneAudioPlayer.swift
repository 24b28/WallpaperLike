import AVFoundation
import Foundation

/// Plays embedded ambient sound tracks from `scene.pkg` or loose files using `AVAudioPlayer(data:)`.
///
/// Efficiency & power choices:
/// - Plays directly from in-memory `Data` (zero temporary files written to disk).
/// - When muted, stops and does not run audio decoding at all.
/// - Cleanly pauses on occlusion/sleep and releases all players on extended-pause teardown.
@MainActor
public final class SceneAudioPlayer {
    private struct TrackPlayer {
        let baseVolume: Float
        let player: AVAudioPlayer
    }

    private var tracks: [TrackPlayer] = []
    private var isMuted: Bool = true
    private var masterVolume: Float = 0.0
    private var isPaused: Bool = false

    public init() {}

    public func load(tracks audioTracks: [SceneAudioTrack], bundle: LoadedSceneBundle, muted: Bool, volume: Float) {
        teardown()
        self.isMuted = muted
        self.masterVolume = min(max(volume, 0.0), 1.0)
        self.isPaused = false

        for track in audioTracks {
            let data: Data?
            switch track.source {
            case .pkgPath(let path):
                data = bundle.archive?.data(forPath: path)
            case .filePath(let path):
                data = try? Data(contentsOf: URL(fileURLWithPath: path))
            case .procedural:
                data = nil
            }
            guard let data, let player = try? AVAudioPlayer(data: data) else { continue }
            player.numberOfLoops = track.loop ? -1 : 0
            player.volume = muted ? 0.0 : (track.volume * masterVolume)
            tracks.append(TrackPlayer(baseVolume: track.volume, player: player))
        }

        if !muted {
            for item in tracks {
                item.player.prepareToPlay()
                item.player.play()
            }
        }
    }

    public func setAudio(muted: Bool, volume: Float) {
        self.isMuted = muted
        self.masterVolume = min(max(volume, 0.0), 1.0)
        for item in tracks {
            if muted {
                item.player.stop()
                item.player.volume = 0.0
            } else {
                item.player.volume = item.baseVolume * masterVolume
                if !isPaused && !item.player.isPlaying {
                    item.player.play()
                }
            }
        }
    }

    public func pause() {
        isPaused = true
        for item in tracks {
            item.player.pause()
        }
    }

    public func resume() {
        isPaused = false
        guard !isMuted else { return }
        for item in tracks {
            item.player.volume = item.baseVolume * masterVolume
            item.player.play()
        }
    }

    public func teardown() {
        for item in tracks {
            item.player.stop()
        }
        tracks.removeAll()
    }
}
