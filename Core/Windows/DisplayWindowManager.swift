import AppKit
import CoreGraphics
import Foundation

public extension NSScreen {
    /// Stable `CGDirectDisplayID` for this `NSScreen`.
    var displayID: CGDirectDisplayID {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        if let number = deviceDescription[key] as? NSNumber {
            return CGDirectDisplayID(number.uint32Value)
        }
        return CGMainDisplayID()
    }

    /// Human-friendly display name for the menu-bar UI.
    var displayTitle: String {
        localizedName.isEmpty ? "Display \(displayID)" : localizedName
    }
}

/// Snapshot of a connected display's metadata for UI and coordination.
public struct ConnectedDisplayInfo: Equatable, Identifiable, Sendable {
    public let id: CGDirectDisplayID
    public let name: String
    public let frame: CGRect
    public let backingScaleFactor: CGFloat
    public let isPrimary: Bool

    public init(
        id: CGDirectDisplayID,
        name: String,
        frame: CGRect,
        backingScaleFactor: CGFloat,
        isPrimary: Bool
    ) {
        self.id = id
        self.name = name
        self.frame = frame
        self.backingScaleFactor = backingScaleFactor
        self.isPrimary = isPrimary
    }
}

/// Manages one `DesktopWallpaperWindow` per connected `NSScreen`, keyed by `CGDirectDisplayID`.
@MainActor
public final class DisplayWindowManager {
    public private(set) var windows: [CGDirectDisplayID: DesktopWallpaperWindow] = [:]
    public private(set) var connectedDisplays: [ConnectedDisplayInfo] = []

    public var usePlusOneLevelOffset: Bool {
        didSet {
            guard oldValue != usePlusOneLevelOffset else { return }
            for window in windows.values {
                window.applyDesktopWindowLevel(usePlusOneOffset: usePlusOneLevelOffset)
            }
        }
    }

    /// Invoked whenever displays are added, removed, or reconfigured.
    public var onDisplaysChanged: (([ConnectedDisplayInfo], Set<CGDirectDisplayID>, Set<CGDirectDisplayID>) -> Void)?

    private var screenObserver: NSObjectProtocol?

    public init(usePlusOneLevelOffset: Bool = false) {
        self.usePlusOneLevelOffset = usePlusOneLevelOffset
    }

    public func start() {
        reconcileScreens()

        guard screenObserver == nil else { return }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconcileScreens()
            }
        }
    }

    public func stop() {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        for window in windows.values {
            window.orderOut(nil)
            window.close()
        }
        windows.removeAll()
        connectedDisplays.removeAll()
    }

    public func window(for displayID: CGDirectDisplayID) -> DesktopWallpaperWindow? {
        windows[displayID]
    }

    public func reconcileScreens() {
        let screens = NSScreen.screens
        let mainID = CGMainDisplayID()

        var seenIDs = Set<CGDirectDisplayID>()
        var addedIDs = Set<CGDirectDisplayID>()
        var infos: [ConnectedDisplayInfo] = []

        for screen in screens {
            let id = screen.displayID
            seenIDs.insert(id)

            let info = ConnectedDisplayInfo(
                id: id,
                name: screen.displayTitle,
                frame: screen.frame,
                backingScaleFactor: screen.backingScaleFactor,
                isPrimary: id == mainID
            )
            infos.append(info)

            if let existing = windows[id] {
                existing.updateGeometry(for: screen)
                existing.orderFrontRegardless()
            } else {
                let window = DesktopWallpaperWindow(
                    screen: screen,
                    displayID: id,
                    usePlusOneLevelOffset: usePlusOneLevelOffset
                )
                window.orderFrontRegardless()
                windows[id] = window
                addedIDs.insert(id)
            }
        }

        var removedIDs = Set<CGDirectDisplayID>()
        for existingID in Array(windows.keys) where !seenIDs.contains(existingID) {
            if let window = windows.removeValue(forKey: existingID) {
                window.orderOut(nil)
                window.close()
            }
            removedIDs.insert(existingID)
        }

        connectedDisplays = infos.sorted { lhs, rhs in
            if lhs.isPrimary != rhs.isPrimary { return lhs.isPrimary }
            return lhs.id < rhs.id
        }

        onDisplaysChanged?(connectedDisplays, addedIDs, removedIDs)
    }
}
