import CoreGraphics
import Foundation
import XCTest
@testable import WallpaperLikeCore

final class OcclusionGeometryTests: XCTestCase {
    private let ownPID: pid_t = 9999
    private let otherPID: pid_t = 1234

    func testOverlappingWindowsDoNotDoubleCount() {
        let display = DisplayBounds(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1000, height: 1000))
        // Two 600x1000 windows overlapping heavily: union covers x in [0, 800] -> 80%, not 120%.
        let windows = [
            WindowInfoSnapshot(ownerPID: otherPID, layer: 0, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 600, height: 1000)),
            WindowInfoSnapshot(ownerPID: otherPID, layer: 0, alpha: 1.0, bounds: CGRect(x: 200, y: 0, width: 600, height: 1000))
        ]

        let results = OcclusionGeometry.evaluate(displays: [display], windows: windows, ownPID: ownPID)
        let result = try! XCTUnwrap(results[1])

        XCTAssertEqual(result.coverageRatio, 0.80, accuracy: 0.0001)
        XCTAssertFalse(result.isOccluded)
        XCTAssertFalse(result.isFullscreenActive)
    }

    func testTiledWindowsTriggerOcclusionAt95Percent() {
        let display = DisplayBounds(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        // Two tiled windows below a 24px menu bar: height = 1056 / 1080 = 97.78% >= 95%.
        let windows = [
            WindowInfoSnapshot(ownerPID: otherPID, layer: 0, alpha: 1.0, bounds: CGRect(x: 0, y: 24, width: 960, height: 1056)),
            WindowInfoSnapshot(ownerPID: otherPID, layer: 0, alpha: 1.0, bounds: CGRect(x: 960, y: 24, width: 960, height: 1056))
        ]

        let results = OcclusionGeometry.evaluate(displays: [display], windows: windows, ownPID: ownPID)
        let result = try! XCTUnwrap(results[1])

        XCTAssertGreaterThanOrEqual(result.coverageRatio, 0.95)
        XCTAssertTrue(result.isOccluded)
        XCTAssertFalse(result.isFullscreenActive)
    }

    func testFiltersOwnPIDWrongLayerAndNonOpaqueWindows() {
        let display = DisplayBounds(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1000, height: 1000))
        let windows = [
            // Own app window — must be ignored.
            WindowInfoSnapshot(ownerPID: ownPID, layer: 0, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000)),
            // Wrong layer (e.g., floating / overlay / desktop) — must be ignored.
            WindowInfoSnapshot(ownerPID: otherPID, layer: 3, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000)),
            WindowInfoSnapshot(ownerPID: otherPID, layer: -20, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000)),
            // Semi-transparent window (alpha < 0.99) — must be ignored.
            WindowInfoSnapshot(ownerPID: otherPID, layer: 0, alpha: 0.95, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000)),
            // Off-screen window — must be ignored.
            WindowInfoSnapshot(ownerPID: otherPID, layer: 0, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000), isOnScreen: false),
            // One small qualifying window (25%).
            WindowInfoSnapshot(ownerPID: otherPID, layer: 0, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 500, height: 500))
        ]

        let results = OcclusionGeometry.evaluate(displays: [display], windows: windows, ownPID: ownPID)
        let result = try! XCTUnwrap(results[1])

        XCTAssertEqual(result.coverageRatio, 0.25, accuracy: 0.0001)
        XCTAssertFalse(result.isOccluded)
    }

    func testFullscreenWindowDetection() {
        let display = DisplayBounds(displayID: 1, frame: CGRect(x: 0, y: 0, width: 2560, height: 1600))
        let windows = [
            WindowInfoSnapshot(ownerPID: otherPID, layer: 0, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 2560, height: 1600))
        ]

        let results = OcclusionGeometry.evaluate(displays: [display], windows: windows, ownPID: ownPID)
        let result = try! XCTUnwrap(results[1])

        XCTAssertEqual(result.coverageRatio, 1.0, accuracy: 0.0001)
        XCTAssertTrue(result.isOccluded)
        XCTAssertTrue(result.isFullscreenActive)
    }

    func testMultiMonitorNegativeCoordinatesAndWindowClipping() {
        // Left secondary display at negative X, primary display at (0, 0).
        let leftDisplay = DisplayBounds(displayID: 2, frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080))
        let primaryDisplay = DisplayBounds(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))

        // Window covers all of left display and bleeds 192px (10%) into primary display.
        let spanningWindow = WindowInfoSnapshot(
            ownerPID: otherPID,
            layer: 0,
            alpha: 1.0,
            bounds: CGRect(x: -1920, y: 0, width: 2112, height: 1080)
        )

        let results = OcclusionGeometry.evaluate(
            displays: [leftDisplay, primaryDisplay],
            windows: [spanningWindow],
            ownPID: ownPID
        )

        let leftResult = try! XCTUnwrap(results[2])
        let primaryResult = try! XCTUnwrap(results[1])

        XCTAssertEqual(leftResult.coverageRatio, 1.0, accuracy: 0.0001)
        XCTAssertTrue(leftResult.isOccluded)
        XCTAssertTrue(leftResult.isFullscreenActive)

        XCTAssertEqual(primaryResult.coverageRatio, 0.10, accuracy: 0.0001)
        XCTAssertFalse(primaryResult.isOccluded)
        XCTAssertFalse(primaryResult.isFullscreenActive)
    }
}
