import CoreGraphics
import Foundation
import Metal
import XCTest
@testable import WallpaperLikeCore
@testable import WallpaperLikeEngines

final class Phase2EnginesTests: XCTestCase {
    func testMetalTimeWrapAndCursorNormalization() {
        XCTAssertEqual(MetalShaderMath.wrappedTime(0.0), 0.0, accuracy: 0.0001)
        XCTAssertEqual(MetalShaderMath.wrappedTime(3605.25), 5.25, accuracy: 0.0001)
        XCTAssertEqual(MetalShaderMath.wrappedTime(-1.0), 3599.0, accuracy: 0.0001)

        let screen = CGRect(x: 100, y: 200, width: 1000, height: 500)
        // Top-left in AppKit coordinates is (minX, maxY) -> UV (0, 0).
        let topLeft = MetalShaderMath.normalizedCursor(mouseLocation: CGPoint(x: 100, y: 700), in: screen)
        XCTAssertEqual(topLeft.x, 0.0, accuracy: 0.0001)
        XCTAssertEqual(topLeft.y, 0.0, accuracy: 0.0001)

        // Bottom-right in AppKit coordinates is (maxX, minY) -> UV (1, 1).
        let bottomRight = MetalShaderMath.normalizedCursor(mouseLocation: CGPoint(x: 1100, y: 200), in: screen)
        XCTAssertEqual(bottomRight.x, 1.0, accuracy: 0.0001)
        XCTAssertEqual(bottomRight.y, 1.0, accuracy: 0.0001)

        // Out-of-bounds cursor clamps cleanly to [0, 1].
        let outside = MetalShaderMath.normalizedCursor(mouseLocation: CGPoint(x: -500, y: 9999), in: screen)
        XCTAssertEqual(outside.x, 0.0, accuracy: 0.0001)
        XCTAssertEqual(outside.y, 0.0, accuracy: 0.0001)
    }

    func testStarterAuroraMSLCompilesOnMetalDevice() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device available in test environment.")
        }
        let library = try await device.makeLibrary(source: ShaderTemplates.starterAuroraMSL, options: nil)
        XCTAssertNotNil(library.makeFunction(name: "wallpaperVertex"))
        XCTAssertNotNil(library.makeFunction(name: "wallpaperFragment"))
    }

    func testHEVCTargetDimensionsPreserveAspectAndEvenAlign() {
        // 4K 16:9 downscaled to 1440p cap -> 2560x1440.
        let scaled4K = HEVCIngestTranscoder.targetDimensions(
            sourceWidth: 3840,
            sourceHeight: 2160,
            maxWidth: 2560,
            maxHeight: 1440
        )
        XCTAssertEqual(scaled4K.width, 2560)
        XCTAssertEqual(scaled4K.height, 1440)

        // Smaller 1080p source should never be upscaled.
        let noUpscale = HEVCIngestTranscoder.targetDimensions(
            sourceWidth: 1920,
            sourceHeight: 1080,
            maxWidth: 2560,
            maxHeight: 1440
        )
        XCTAssertEqual(noUpscale.width, 1920)
        XCTAssertEqual(noUpscale.height, 1080)

        // Odd source dimensions are aligned to even numbers for YUV 4:2:0 HEVC encoding.
        let odd = HEVCIngestTranscoder.targetDimensions(
            sourceWidth: 1001,
            sourceHeight: 501,
            maxWidth: 1920,
            maxHeight: 1080
        )
        XCTAssertEqual(odd.width % 2, 0)
        XCTAssertEqual(odd.height % 2, 0)
    }

    func testWebWallpaperScriptsShimGeneration() {
        XCTAssertEqual(WebWallpaperScripts.clampedFPS(120), 60)
        XCTAssertEqual(WebWallpaperScripts.clampedFPS(1), 5)
        XCTAssertEqual(WebWallpaperScripts.clampedFPS(30), 30)

        let bootstrap = WebWallpaperScripts.bootstrapScript(initialFPS: 24, initiallyMuted: true)
        XCTAssertTrue(bootstrap.contains("1000 / 24"))
        XCTAssertTrue(bootstrap.contains("visibilitychange"))
        XCTAssertTrue(bootstrap.contains("__wallpaperLikeSetHidden"))
        XCTAssertTrue(bootstrap.contains("__wallpaperLikeSetFPS"))
        XCTAssertEqual(
            WebWallpaperScripts.setHiddenScript(true),
            "window.__wallpaperLikeSetHidden && window.__wallpaperLikeSetHidden(true);"
        )
    }

    func testPhase1DisplayConfigDecodesBackwardCompatibly() throws {
        // Legacy Phase 1 JSON without `kind`, `targetFPS`, `metalRenderScale`, etc.
        let phase1JSON = """
        {
          "mediaPath": "/tmp/loop.mp4",
          "fillMode": "fill",
          "playbackRate": 1.0,
          "isMuted": true,
          "volume": 0.0,
          "dimmingOpacity": 0.0,
          "useNativeRetinaScale": false
        }
        """
        let decoded = try JSONDecoder().decode(DisplayWallpaperConfig.self, from: Data(phase1JSON.utf8))
        XCTAssertEqual(decoded.kind, .video)
        XCTAssertEqual(decoded.mediaPath, "/tmp/loop.mp4")
        XCTAssertEqual(decoded.targetFPS, 30.0)
        XCTAssertEqual(decoded.metalRenderScale, 0.75, accuracy: 0.0001)
        XCTAssertFalse(decoded.enableMouseTracking)
    }
}
