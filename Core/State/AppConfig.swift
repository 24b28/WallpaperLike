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
    public var mediaPath: String?
    public var fillMode: WallpaperFillMode
    public var playbackRate: Float
    public var isMuted: Bool
    public var volume: Float
    public var dimmingOpacity: Double
    public var useNativeRetinaScale: Bool

    public init(
        mediaPath: String? = nil,
        fillMode: WallpaperFillMode = .fill,
        playbackRate: Float = 1.0,
        isMuted: Bool = true,
        volume: Float = 0.0,
        dimmingOpacity: Double = 0.0,
        useNativeRetinaScale: Bool = false
    ) {
        self.mediaPath = mediaPath
        self.fillMode = fillMode
        self.playbackRate = playbackRate
        self.isMuted = isMuted
        self.volume = volume
        self.dimmingOpacity = dimmingOpacity
        self.useNativeRetinaScale = useNativeRetinaScale
    }

    public var mediaURL: URL? {
        guard let mediaPath, !mediaPath.isEmpty else { return nil }
        return URL(fileURLWithPath: mediaPath)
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
        useDesktopWindowLevelPlusOne: Bool = false,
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
