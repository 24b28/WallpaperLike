import CoreGraphics
import Foundation
import QuartzCore

/// Rendering engine type for a display's wallpaper.
public enum WallpaperKind: String, Codable, CaseIterable, Sendable {
    case video
    case scene
    case metalShader
    case web

    public var displayName: String {
        switch self {
        case .video: return "Video"
        case .scene: return "Scene"
        case .metalShader: return "Metal"
        case .web: return "Web"
        }
    }
}

/// How wallpaper media scales to fill a display's bounds.
public enum WallpaperFillMode: String, Codable, CaseIterable, Sendable {
    case fill
    case fit
    case stretch

    public var displayName: String {
        switch self {
        case .fill: return "Fill"
        case .fit: return "Fit"
        case .stretch: return "Stretch"
        }
    }
}

/// Configuration passed when attaching or updating a wallpaper engine.
public struct WallpaperRenderConfiguration: Equatable, Sendable {
    public var mediaURL: URL
    public var fillMode: WallpaperFillMode
    public var playbackRate: Float
    public var isMuted: Bool
    public var volume: Float
    public var useNativeRetinaScale: Bool
    public var backingScaleFactor: CGFloat

    // Phase 2 optional parameters (defaulted for full Phase 1 compatibility).
    public var targetFPS: Float
    public var metalRenderScale: CGFloat
    public var enableMouseTracking: Bool
    public var screenFrame: CGRect
    public var videoPostProcessURL: URL?

    public init(
        mediaURL: URL,
        fillMode: WallpaperFillMode = .fill,
        playbackRate: Float = 1.0,
        isMuted: Bool = true,
        volume: Float = 0.0,
        useNativeRetinaScale: Bool = false,
        backingScaleFactor: CGFloat = 2.0,
        targetFPS: Float = 30.0,
        metalRenderScale: CGFloat = 0.75,
        enableMouseTracking: Bool = false,
        screenFrame: CGRect = .zero,
        videoPostProcessURL: URL? = nil
    ) {
        self.mediaURL = mediaURL
        self.fillMode = fillMode
        self.playbackRate = playbackRate
        self.isMuted = isMuted
        self.volume = volume
        self.useNativeRetinaScale = useNativeRetinaScale
        self.backingScaleFactor = backingScaleFactor
        self.targetFPS = targetFPS
        self.metalRenderScale = metalRenderScale
        self.enableMouseTracking = enableMouseTracking
        self.screenFrame = screenFrame
        self.videoPostProcessURL = videoPostProcessURL
    }
}

/// Common interface for wallpaper rendering engines (Phase 1: Video; Phase 2: Metal, WebKit).
///
/// All lifecycle mutations happen on `@MainActor` because engines attach directly to AppKit/CoreAnimation
/// layers hosted by `DesktopWallpaperWindow`. Heavy decoding, asset inspection, and snapshot rendering
/// must be performed off the main thread inside the engine implementation.
@MainActor
public protocol WallpaperEngine: AnyObject {
    /// Loads and starts rendering into `hostLayer`.
    func start(in hostLayer: CALayer, configuration: WallpaperRenderConfiguration) async throws

    /// Immediately halts playback/rendering while keeping resources warm for fast resume.
    func pause()

    /// Resumes playback at the given effective rate.
    func resume(atRate rate: Float)

    /// Updates playback rate without tearing down the engine.
    func setPlaybackRate(_ rate: Float)

    /// Updates mute state and volume. Video engines should disable audio tracks when muted.
    func setAudio(muted: Bool, volume: Float)

    /// Updates how content fills the display layer.
    func setFillMode(_ fillMode: WallpaperFillMode)

    /// Updates layer contents scale (1.0 default vs native Retina backing scale).
    func setRetinaScale(useNativeRetinaScale: Bool, backingScaleFactor: CGFloat)

    /// Updates bounds when the display resizes.
    func updateBounds(_ bounds: CGRect)

    /// Captures a static frame for extended-pause snapshot teardown.
    func captureSnapshot() async -> CGImage?

    /// Releases all playback/GPU resources and removes any sublayers added to `hostLayer`.
    func teardown()
}
