import Foundation
import XCTest
@testable import WallpaperLikeCore
@testable import WallpaperLikeEngines

final class AppConfigTests: XCTestCase {
    func testConfigStoreRoundTripPersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WallpaperLikeTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let configURL = tempDir.appendingPathComponent("config.json")
        let store = ConfigStore(fileURL: configURL)

        var original = AppConfig.default
        original.isGloballyPaused = true
        original.pauseOnBattery = false
        original.secondaryDisplayPolicy = .halfRate
        original.extendedPauseSnapshotDelaySeconds = 60.0
        original.useDesktopWindowLevelPlusOne = true
        original.setDisplayConfig(
            DisplayWallpaperConfig(
                mediaPath: "/Users/example/Movies/loop.mp4",
                fillMode: .fit,
                playbackRate: 0.75,
                isMuted: false,
                volume: 0.35,
                dimmingOpacity: 0.25,
                useNativeRetinaScale: true
            ),
            for: 42
        )

        try store.saveSync(original)
        let loaded = store.loadSync()

        XCTAssertEqual(loaded, original)
        XCTAssertEqual(loaded.displayConfig(for: 42).mediaURL?.path, "/Users/example/Movies/loop.mp4")
        XCTAssertEqual(loaded.displayConfig(for: 999), .default)
    }

    func testMissingAndCorruptConfigFallBackToDefaults() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WallpaperLikeTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let missingURL = tempDir.appendingPathComponent("does-not-exist.json")
        XCTAssertEqual(ConfigStore(fileURL: missingURL).loadSync(), .default)

        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let corruptURL = tempDir.appendingPathComponent("corrupt.json")
        try Data("{ invalid json !!!".utf8).write(to: corruptURL)
        XCTAssertEqual(ConfigStore(fileURL: corruptURL).loadSync(), .default)
    }

    func testPartialJSONDecodesWithFallbackDefaults() throws {
        let partialJSON = """
        {
          "pauseOnBattery": false,
          "useDesktopWindowLevelPlusOne": true
        }
        """
        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data(partialJSON.utf8))
        XCTAssertFalse(decoded.pauseOnBattery)
        XCTAssertTrue(decoded.useDesktopWindowLevelPlusOne)
        XCTAssertTrue(decoded.pauseOnOcclusion)
        XCTAssertEqual(decoded.extendedPauseSnapshotDelaySeconds, 45.0)
        XCTAssertEqual(decoded.secondaryDisplayPolicy, .fullSpeed)
        XCTAssertTrue(decoded.displays.isEmpty)
    }
}
