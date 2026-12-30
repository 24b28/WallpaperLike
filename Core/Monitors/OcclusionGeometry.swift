import CoreGraphics
import Foundation

/// Display bounds in Quartz global display coordinates (top-left origin of primary display,
/// matching `CGDisplayBounds` and `kCGWindowBounds`).
public struct DisplayBounds: Equatable, Sendable {
    public let displayID: CGDirectDisplayID
    public let frame: CGRect

    public init(displayID: CGDirectDisplayID, frame: CGRect) {
        self.displayID = displayID
        self.frame = frame
    }
}

/// Lightweight, Sendable representation of a window entry from `CGWindowListCopyWindowInfo`.
public struct WindowInfoSnapshot: Equatable, Sendable {
    public let windowID: CGWindowID
    public let ownerPID: pid_t
    public let layer: Int
    public let alpha: Double
    public let bounds: CGRect
    public let isOnScreen: Bool

    public init(
        windowID: CGWindowID = 0,
        ownerPID: pid_t,
        layer: Int = 0,
        alpha: Double = 1.0,
        bounds: CGRect,
        isOnScreen: Bool = true
    ) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.layer = layer
        self.alpha = alpha
        self.bounds = bounds
        self.isOnScreen = isOnScreen
    }
}

/// Occlusion evaluation outcome for a single display.
public struct DisplayOcclusionResult: Equatable, Sendable {
    public let displayID: CGDirectDisplayID
    /// Fraction `[0.0, 1.0]` of the display area covered by the union of qualifying opaque windows.
    public let coverageRatio: Double
    /// `true` when `coverageRatio >= coverageThreshold`.
    public let isOccluded: Bool
    /// `true` when a single opaque layer-0 window covers essentially the full display including the menu-bar edge,
    /// indicating a native macOS fullscreen Space without relying on legacy window titles.
    public let isFullscreenActive: Bool

    public init(
        displayID: CGDirectDisplayID,
        coverageRatio: Double,
        isOccluded: Bool,
        isFullscreenActive: Bool
    ) {
        self.displayID = displayID
        self.coverageRatio = coverageRatio
        self.isOccluded = isOccluded
        self.isFullscreenActive = isFullscreenActive
    }
}

/// Pure geometric occlusion evaluator (no AppKit/WindowServer calls — directly unit-testable).
public enum OcclusionGeometry {
    /// Default coverage ratio required to consider a display occluded (95%).
    public static let defaultCoverageThreshold: Double = 0.95
    /// Minimum window alpha to treat a window as opaque.
    public static let minimumOpaqueAlpha: Double = 0.99

    /// Evaluates occlusion for every display in `displays` using `windows`.
    public static func evaluate(
        displays: [DisplayBounds],
        windows: [WindowInfoSnapshot],
        ownPID: pid_t,
        coverageThreshold: Double = defaultCoverageThreshold
    ) -> [CGDirectDisplayID: DisplayOcclusionResult] {
        // Filter to on-screen, opaque, normal-layer (layer == 0) windows owned by other processes.
        let qualifyingWindows = windows.filter { window in
            window.isOnScreen
                && window.ownerPID != ownPID
                && window.layer == 0
                && window.alpha >= minimumOpaqueAlpha
                && window.bounds.width > 0
                && window.bounds.height > 0
        }

        var results: [CGDirectDisplayID: DisplayOcclusionResult] = [:]
        results.reserveCapacity(displays.count)

        for display in displays {
            let displayArea = Double(display.frame.width * display.frame.height)
            guard displayArea > 0 else {
                results[display.displayID] = DisplayOcclusionResult(
                    displayID: display.displayID,
                    coverageRatio: 0,
                    isOccluded: false,
                    isFullscreenActive: false
                )
                continue
            }

            var clippedRects: [CGRect] = []
            var isFullscreen = false

            for window in qualifyingWindows {
                let intersection = window.bounds.intersection(display.frame)
                guard !intersection.isNull, !intersection.isEmpty else { continue }
                clippedRects.append(intersection)

                // Heuristic for native fullscreen Space without using legacy "Fullscreen Backdrop" names:
                // A single opaque normal-layer window covering >= 99% of the entire display frame
                // (including the top menu-bar strip, which maximized non-fullscreen windows do not cover).
                let singleCoverage = Double(intersection.width * intersection.height) / displayArea
                let coversTopEdge = abs(intersection.minY - display.frame.minY) <= 1.0
                let coversFullHeight = abs(intersection.height - display.frame.height) <= 2.0
                if singleCoverage >= 0.99 && coversTopEdge && coversFullHeight {
                    isFullscreen = true
                }
            }

            let coveredArea = unionArea(of: clippedRects)
            let ratio = min(max(coveredArea / displayArea, 0.0), 1.0)
            results[display.displayID] = DisplayOcclusionResult(
                displayID: display.displayID,
                coverageRatio: ratio,
                isOccluded: ratio >= coverageThreshold,
                isFullscreenActive: isFullscreen
            )
        }

        return results
    }

    /// Computes the exact 2D union area of axis-aligned rectangles via vertical sweep-line.
    /// Avoids double-counting overlapping windows while accurately summing tiled windows.
    public static func unionArea(of rects: [CGRect]) -> Double {
        guard !rects.isEmpty else { return 0 }
        if rects.count == 1 {
            return Double(rects[0].width * rects[0].height)
        }

        var xs: [Double] = []
        xs.reserveCapacity(rects.count * 2)
        for rect in rects {
            xs.append(Double(rect.minX))
            xs.append(Double(rect.maxX))
        }
        xs.sort()

        // Deduplicate X coordinates to form vertical slabs.
        var uniqueXs: [Double] = []
        uniqueXs.reserveCapacity(xs.count)
        for x in xs {
            if let last = uniqueXs.last, abs(x - last) < 1e-9 {
                continue
            }
            uniqueXs.append(x)
        }

        guard uniqueXs.count >= 2 else { return 0 }

        var totalArea = 0.0
        var yIntervals: [(Double, Double)] = []
        yIntervals.reserveCapacity(rects.count)

        for i in 0..<(uniqueXs.count - 1) {
            let x0 = uniqueXs[i]
            let x1 = uniqueXs[i + 1]
            let slabWidth = x1 - x0
            guard slabWidth > 0 else { continue }

            yIntervals.removeAll(keepingCapacity: true)
            for rect in rects {
                if Double(rect.minX) <= x0 + 1e-9 && Double(rect.maxX) >= x1 - 1e-9 {
                    yIntervals.append((Double(rect.minY), Double(rect.maxY)))
                }
            }
            guard !yIntervals.isEmpty else { continue }

            yIntervals.sort { $0.0 < $1.0 }
            var mergedHeight = 0.0
            var currentStart = yIntervals[0].0
            var currentEnd = yIntervals[0].1

            for interval in yIntervals.dropFirst() {
                if interval.0 <= currentEnd {
                    currentEnd = max(currentEnd, interval.1)
                } else {
                    mergedHeight += currentEnd - currentStart
                    currentStart = interval.0
                    currentEnd = interval.1
                }
            }
            mergedHeight += currentEnd - currentStart
            totalArea += slabWidth * mergedHeight
        }

        return totalArea
    }
}
