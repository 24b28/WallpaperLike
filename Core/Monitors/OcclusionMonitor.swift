import AppKit
import CoreGraphics
import Foundation

/// Snapshot emitted by `OcclusionMonitor` after each coalesced inspection pass.
public struct OcclusionUpdate: Equatable, Sendable {
    public let perDisplay: [CGDirectDisplayID: DisplayOcclusionResult]
    public let activeDisplayID: CGDirectDisplayID?

    public init(
        perDisplay: [CGDirectDisplayID: DisplayOcclusionResult],
        activeDisplayID: CGDirectDisplayID?
    ) {
        self.perDisplay = perDisplay
        self.activeDisplayID = activeDisplayID
    }
}

/// Event-driven + coalesced fallback monitor for display occlusion and fullscreen Spaces.
///
/// WindowServer heuristic note:
/// `CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)` returns bounds, PID, layer,
/// and alpha for on-screen windows without requiring Screen Recording permission (window names are
/// intentionally not read). Checks run on a `.utility` QoS queue, triggered by workspace space/app
/// notifications plus a low-frequency fallback timer with generous leeway (1.5s) to catch window
/// drags, resizes, and tiling changes without waking the CPU frequently.
public final class OcclusionMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.local.WallpaperLike.OcclusionMonitor", qos: .utility)
    private let ownPID: pid_t = ProcessInfo.processInfo.processIdentifier
    private let fallbackIntervalSeconds: TimeInterval
    private let fallbackLeewaySeconds: TimeInterval

    private var workspaceObservers: [NSObjectProtocol] = []
    private var fallbackTimer: DispatchSourceTimer?
    private var pendingCoalescedWork: DispatchWorkItem?
    private var lastUpdate: OcclusionUpdate?
    private var isRunning = false

    private let onUpdate: @Sendable (OcclusionUpdate) -> Void

    public init(
        fallbackIntervalSeconds: TimeInterval = 3.0,
        fallbackLeewaySeconds: TimeInterval = 1.5,
        onUpdate: @escaping @Sendable (OcclusionUpdate) -> Void
    ) {
        self.fallbackIntervalSeconds = fallbackIntervalSeconds
        self.fallbackLeewaySeconds = fallbackLeewaySeconds
        self.onUpdate = onUpdate
    }

    deinit {
        stop()
    }

    public func start() {
        queue.async { [weak self] in
            guard let self, !self.isRunning else { return }
            self.isRunning = true

            let center = NSWorkspace.shared.notificationCenter
            let spaceObs = center.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.scheduleCoalescedCheck(delay: 0.15)
            }

            let appObs = center.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.scheduleCoalescedCheck(delay: 0.15)
            }

            self.workspaceObservers = [spaceObs, appObs]

            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(
                deadline: .now() + self.fallbackIntervalSeconds,
                repeating: self.fallbackIntervalSeconds,
                leeway: .milliseconds(Int(self.fallbackLeewaySeconds * 1000))
            )
            timer.setEventHandler { [weak self] in
                self?.performCheck()
            }
            timer.resume()
            self.fallbackTimer = timer

            self.performCheck()
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.isRunning = false
            self.pendingCoalescedWork?.cancel()
            self.pendingCoalescedWork = nil
            self.fallbackTimer?.cancel()
            self.fallbackTimer = nil

            let center = NSWorkspace.shared.notificationCenter
            for observer in self.workspaceObservers {
                center.removeObserver(observer)
            }
            self.workspaceObservers.removeAll()
        }
    }

    /// Triggers an immediate coalesced check (e.g., after display hot-plug).
    public func triggerCheck() {
        scheduleCoalescedCheck(delay: 0.1)
    }

    private func scheduleCoalescedCheck(delay: TimeInterval) {
        queue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.pendingCoalescedWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.performCheck()
            }
            self.pendingCoalescedWork = work
            self.queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func performCheck() {
        guard isRunning else { return }

        let displays = Self.currentDisplayBounds()
        guard !displays.isEmpty else { return }

        let windows = Self.captureOnScreenWindows()
        let perDisplay = OcclusionGeometry.evaluate(
            displays: displays,
            windows: windows,
            ownPID: ownPID
        )

        let activeDisplayID = Self.detectActiveDisplayID(displays: displays, windows: windows)
        let update = OcclusionUpdate(perDisplay: perDisplay, activeDisplayID: activeDisplayID)

        if update != lastUpdate {
            lastUpdate = update
            onUpdate(update)
        }
    }

    private static func currentDisplayBounds() -> [DisplayBounds] {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            return []
        }
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &displayIDs, &displayCount) == .success else {
            return []
        }
        return displayIDs.prefix(Int(displayCount)).map { id in
            DisplayBounds(displayID: id, frame: CGDisplayBounds(id))
        }
    }

    private static func captureOnScreenWindows() -> [WindowInfoSnapshot] {
        guard let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        var snapshots: [WindowInfoSnapshot] = []
        snapshots.reserveCapacity(rawList.count)

        for entry in rawList {
            guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = entry[kCGWindowLayer as String] as? Int,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }

            let windowID = (entry[kCGWindowNumber as String] as? CGWindowID) ?? 0
            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
            let isOnScreen = (entry[kCGWindowIsOnscreen as String] as? Bool) ?? true

            snapshots.append(
                WindowInfoSnapshot(
                    windowID: windowID,
                    ownerPID: pid,
                    layer: layer,
                    alpha: alpha,
                    bounds: bounds,
                    isOnScreen: isOnScreen
                )
            )
        }

        return snapshots
    }

    /// Identifies the currently active display using the frontmost app's top window, falling back to primary display.
    private static func detectActiveDisplayID(
        displays: [DisplayBounds],
        windows: [WindowInfoSnapshot]
    ) -> CGDirectDisplayID? {
        if let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            if let frontWindow = windows.first(where: { $0.ownerPID == frontPID && $0.layer == 0 && $0.bounds.width > 10 && $0.bounds.height > 10 }) {
                let center = CGPoint(x: frontWindow.bounds.midX, y: frontWindow.bounds.midY)
                if let match = displays.first(where: { $0.frame.contains(center) }) {
                    return match.displayID
                }
            }
        }
        return CGMainDisplayID()
    }
}
