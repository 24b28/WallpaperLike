import CoreGraphics
import Foundation
import WallpaperLikeEngines

/// Policy for non-active (secondary) displays when multiple monitors are connected.
public enum SecondaryDisplayPolicy: String, Codable, CaseIterable, Sendable {
    case fullSpeed
    case halfRate
    case pause

    public var displayName: String {
        switch self {
        case .fullSpeed: return "Full Speed"
        case .halfRate: return "Half Rate"
        case .pause: return "Pause"
        }
    }
}

/// Per-display wallpaper settings persisted in JSON.
public struct DisplayWallpaperConfig: Codable, Equatable, Sendable {
    public var kind: WallpaperKind
    public var mediaPath: String?
    public var webURLString: String?
    public var fillMode: WallpaperFillMode
    public var playbackRate: Float
    public var isMuted: Bool
    public var volume: Float
    public var dimmingOpacity: Double
    public var useNativeRetinaScale: Bool
    /// Target frame rate for Metal and Web engines (default 30 fps).
    public var targetFPS: Float
    /// Metal `CAMetalLayer.contentsScale` multiplier when Retina scale is off (0.5x–1.0x default).
    public var metalRenderScale: Double
    /// Enables passive global mouse tracking for Metal shaders.
    public var enableMouseTracking: Bool
    /// Optional local video file path for zero-copy Metal post-processing.
    public var metalVideoPostProcessPath: String?

    public init(
        kind: WallpaperKind = .video,
        mediaPath: String? = nil,
        webURLString: String? = nil,
        fillMode: WallpaperFillMode = .fill,
        playbackRate: Float = 1.0,
        isMuted: Bool = true,
        volume: Float = 0.0,
        dimmingOpacity: Double = 0.0,
        useNativeRetinaScale: Bool = false,
        targetFPS: Float = 30.0,
        metalRenderScale: Double = 0.75,
        enableMouseTracking: Bool = false,
        metalVideoPostProcessPath: String? = nil
    ) {
        self.kind = kind
        self.mediaPath = mediaPath
        self.webURLString = webURLString
        self.fillMode = fillMode
        self.playbackRate = playbackRate
        self.isMuted = isMuted
        self.volume = volume
        self.dimmingOpacity = dimmingOpacity
        self.useNativeRetinaScale = useNativeRetinaScale
        self.targetFPS = targetFPS
        self.metalRenderScale = metalRenderScale
        self.enableMouseTracking = enableMouseTracking
        self.metalVideoPostProcessPath = metalVideoPostProcessPath
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = DisplayWallpaperConfig.default
        self.kind = try container.decodeIfPresent(WallpaperKind.self, forKey: .kind) ?? defaults.kind
        self.mediaPath = try container.decodeIfPresent(String.self, forKey: .mediaPath)
        self.webURLString = try container.decodeIfPresent(String.self, forKey: .webURLString)
        self.fillMode = try container.decodeIfPresent(WallpaperFillMode.self, forKey: .fillMode) ?? defaults.fillMode
        self.playbackRate = try container.decodeIfPresent(Float.self, forKey: .playbackRate) ?? defaults.playbackRate
        self.isMuted = try container.decodeIfPresent(Bool.self, forKey: .isMuted) ?? defaults.isMuted
        self.volume = try container.decodeIfPresent(Float.self, forKey: .volume) ?? defaults.volume
        self.dimmingOpacity = try container.decodeIfPresent(Double.self, forKey: .dimmingOpacity) ?? defaults.dimmingOpacity
        self.useNativeRetinaScale = try container.decodeIfPresent(Bool.self, forKey: .useNativeRetinaScale) ?? defaults.useNativeRetinaScale
        self.targetFPS = try container.decodeIfPresent(Float.self, forKey: .targetFPS) ?? defaults.targetFPS
        self.metalRenderScale = try container.decodeIfPresent(Double.self, forKey: .metalRenderScale) ?? defaults.metalRenderScale
        self.enableMouseTracking = try container.decodeIfPresent(Bool.self, forKey: .enableMouseTracking) ?? defaults.enableMouseTracking
        self.metalVideoPostProcessPath = try container.decodeIfPresent(String.self, forKey: .metalVideoPostProcessPath)
    }

    public var mediaURL: URL? {
        guard let mediaPath, !mediaPath.isEmpty else { return nil }
        return URL(fileURLWithPath: mediaPath)
    }

    public var webURL: URL? {
        guard let webURLString, !webURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        if webURLString.hasPrefix("/") {
            return URL(fileURLWithPath: webURLString)
        }
        return URL(string: webURLString)
    }

    public var metalVideoPostProcessURL: URL? {
        guard let metalVideoPostProcessPath, !metalVideoPostProcessPath.isEmpty else { return nil }
        return URL(fileURLWithPath: metalVideoPostProcessPath)
    }

    /// Returns true if this display has a configured source ready to run for its selected `kind`.
    public var hasActiveSource: Bool {
        switch kind {
        case .video:
            return mediaURL != nil
        case .scene:
            // Built-in Alpine Dusk scene works even without an external .pkg/.wlscene file.
            return true
        case .metalShader:
            // Built-in starter Aurora shader works even without a custom .metal file.
            return true
        case .web:
            return webURL != nil
        }
    }

    public static let `default` = DisplayWallpaperConfig()
}

/// Top-level persisted application configuration.
public struct AppConfig: Codable, Equatable, Sendable {
    public var isGloballyPaused: Bool
    public var pauseOnBattery: Bool
    public var pauseOnOcclusion: Bool
    public var pauseOnFullscreen: Bool
    public var pauseOnLowPowerMode: Bool
    public var secondaryDisplayPolicy: SecondaryDisplayPolicy
    public var extendedPauseSnapshotDelaySeconds: TimeInterval
    /// Debug toggle: adds `+ 1` to `CGWindowLevelForKey(.desktopWindow)` if desktop stacking differs on newer macOS builds.
    public var useDesktopWindowLevelPlusOne: Bool
    /// Keyed by `String(CGDirectDisplayID)`.
    public var displays: [String: DisplayWallpaperConfig]

    public init(
        isGloballyPaused: Bool = false,
        pauseOnBattery: Bool = true,
        pauseOnOcclusion: Bool = true,
        pauseOnFullscreen: Bool = true,
        pauseOnLowPowerMode: Bool = true,
        secondaryDisplayPolicy: SecondaryDisplayPolicy = .fullSpeed,
        extendedPauseSnapshotDelaySeconds: TimeInterval = 45.0,
        useDesktopWindowLevelPlusOne: Bool = true,
        displays: [String: DisplayWallpaperConfig] = [:]
    ) {
        self.isGloballyPaused = isGloballyPaused
        self.pauseOnBattery = pauseOnBattery
        self.pauseOnOcclusion = pauseOnOcclusion
        self.pauseOnFullscreen = pauseOnFullscreen
        self.pauseOnLowPowerMode = pauseOnLowPowerMode
        self.secondaryDisplayPolicy = secondaryDisplayPolicy
        self.extendedPauseSnapshotDelaySeconds = extendedPauseSnapshotDelaySeconds
        self.useDesktopWindowLevelPlusOne = useDesktopWindowLevelPlusOne
        self.displays = displays
    }

    public static let `default` = AppConfig()

    public func displayConfig(for displayID: CGDirectDisplayID) -> DisplayWallpaperConfig {
        displays[String(displayID)] ?? .default
    }

    public mutating func setDisplayConfig(_ config: DisplayWallpaperConfig, for displayID: CGDirectDisplayID) {
        displays[String(displayID)] = config
    }

    // Custom decoding to tolerate missing keys in older/partial config files.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AppConfig.default
        self.isGloballyPaused = try container.decodeIfPresent(Bool.self, forKey: .isGloballyPaused) ?? defaults.isGloballyPaused
        self.pauseOnBattery = try container.decodeIfPresent(Bool.self, forKey: .pauseOnBattery) ?? defaults.pauseOnBattery
        self.pauseOnOcclusion = try container.decodeIfPresent(Bool.self, forKey: .pauseOnOcclusion) ?? defaults.pauseOnOcclusion
        self.pauseOnFullscreen = try container.decodeIfPresent(Bool.self, forKey: .pauseOnFullscreen) ?? defaults.pauseOnFullscreen
        self.pauseOnLowPowerMode = try container.decodeIfPresent(Bool.self, forKey: .pauseOnLowPowerMode) ?? defaults.pauseOnLowPowerMode
        self.secondaryDisplayPolicy = try container.decodeIfPresent(SecondaryDisplayPolicy.self, forKey: .secondaryDisplayPolicy) ?? defaults.secondaryDisplayPolicy
        self.extendedPauseSnapshotDelaySeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .extendedPauseSnapshotDelaySeconds) ?? defaults.extendedPauseSnapshotDelaySeconds
        self.useDesktopWindowLevelPlusOne = try container.decodeIfPresent(Bool.self, forKey: .useDesktopWindowLevelPlusOne) ?? defaults.useDesktopWindowLevelPlusOne
        self.displays = try container.decodeIfPresent([String: DisplayWallpaperConfig].self, forKey: .displays) ?? defaults.displays
    }
}

/// Persists `AppConfig` as JSON in Application Support on a `.utility` background queue.
public final class ConfigStore: Sendable {
    public let fileURL: URL
    private let ioQueue = DispatchQueue(label: "com.local.WallpaperLike.ConfigStore", qos: .utility)

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            self.fileURL = appSupport
                .appendingPathComponent("WallpaperLike", isDirectory: true)
                .appendingPathComponent("config.json", isDirectory: false)
        }
    }

    /// Loads config synchronously from disk, falling back to `.default` if missing or unreadable.
    public func loadSync() -> AppConfig {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return .default
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            return try decoder.decode(AppConfig.self, from: data)
        } catch {
            return .default
        }
    }

    /// Loads config asynchronously off the main thread.
    public func load() async -> AppConfig {
        let url = fileURL
        return await withCheckedContinuation { continuation in
            ioQueue.async {
                guard FileManager.default.fileExists(atPath: url.path),
                      let data = try? Data(contentsOf: url),
                      let decoded = try? JSONDecoder().decode(AppConfig.self, from: data) else {
                    continuation.resume(returning: .default)
                    return
                }
                continuation.resume(returning: decoded)
            }
        }
    }

    /// Writes config atomically on the `.utility` queue.
    public func save(_ config: AppConfig) {
        let url = fileURL
        ioQueue.async {
            try? Self.write(config, to: url)
        }
    }

    /// Writes config synchronously (useful for tests and clean shutdown).
    public func saveSync(_ config: AppConfig) throws {
        try Self.write(config, to: fileURL)
    }

    private static func write(_ config: AppConfig, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: url, options: .atomic)
    }
}
