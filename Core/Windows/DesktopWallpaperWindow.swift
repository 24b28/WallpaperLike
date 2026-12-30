import AppKit
import CoreGraphics
import QuartzCore

/// Borderless, opaque desktop-level `NSWindow` pinned behind Desktop icons.
///
/// Layering note:
/// `CGWindowLevelForKey(.desktopWindow)` places the window at the standard desktop wallpaper level.
/// On some macOS versions/window-server builds, `desktopWindow` sits directly behind the system wallpaper
/// whereas `desktopWindow + 1` sits above the system wallpaper and still behind Finder desktop icons.
/// We default to `desktopWindow` and expose `usePlusOneLevelOffset` as a live debug toggle.
@MainActor
public final class DesktopWallpaperWindow: NSWindow {
    public let displayID: CGDirectDisplayID

    /// Host layer where the active `WallpaperEngine` attaches its rendering layer (e.g. `AVPlayerLayer`).
    public let engineHostLayer: CALayer = {
        let layer = CALayer()
        layer.isOpaque = true
        layer.backgroundColor = CGColor.black
        layer.masksToBounds = true
        return layer
    }()

    /// Static snapshot layer displayed during extended-pause teardown (`snapshotted` state).
    private let snapshotLayer: CALayer = {
        let layer = CALayer()
        layer.isOpaque = true
        layer.backgroundColor = CGColor.black
        layer.contentsGravity = .resizeAspectFill
        layer.masksToBounds = true
        layer.isHidden = true
        return layer
    }()

    /// Optional dimming overlay. Removed from the layer tree when opacity is 0 so the default path
    /// remains strictly opaque with zero alpha-blending overhead in `WindowServer`.
    private var dimmingLayer: CALayer?
    private var currentDimmingOpacity: Double = 0.0

    public init(screen: NSScreen, displayID: CGDirectDisplayID, usePlusOneLevelOffset: Bool = false) {
        self.displayID = displayID
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        applyDesktopWindowLevel(usePlusOneOffset: usePlusOneLevelOffset)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        ignoresMouseEvents = true
        isOpaque = true
        hasShadow = false
        backgroundColor = .black
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none

        let rootView = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        let rootLayer = CALayer()
        rootLayer.isOpaque = true
        rootLayer.backgroundColor = CGColor.black
        rootLayer.frame = rootView.bounds
        // Set `layer` before `wantsLayer = true` to create a proper AppKit layer-hosting view.
        rootView.layer = rootLayer
        rootView.wantsLayer = true
        contentView = rootView

        engineHostLayer.frame = rootLayer.bounds
        engineHostLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        snapshotLayer.frame = rootLayer.bounds
        snapshotLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]

        rootLayer.addSublayer(engineHostLayer)
        rootLayer.addSublayer(snapshotLayer)

        setFrame(screen.frame, display: true)
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    public func applyDesktopWindowLevel(usePlusOneOffset: Bool) {
        let baseLevel = Int(CGWindowLevelForKey(.desktopWindow))
        level = NSWindow.Level(rawValue: baseLevel + (usePlusOneOffset ? 1 : 0))
        orderFrontRegardless()
    }

    /// Updates window geometry when display resolution or arrangement changes.
    public func updateGeometry(for screen: NSScreen) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        setFrame(screen.frame, display: true)
        let localBounds = CGRect(origin: .zero, size: screen.frame.size)
        contentView?.frame = localBounds
        contentView?.layer?.frame = localBounds
        engineHostLayer.frame = localBounds
        snapshotLayer.frame = localBounds
        dimmingLayer?.frame = localBounds
        CATransaction.commit()
    }

    /// Shows a static `CGImage` snapshot and hides the live engine host layer.
    public func showSnapshot(_ image: CGImage, contentsGravity: CALayerContentsGravity = .resizeAspectFill) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        snapshotLayer.contentsGravity = contentsGravity
        snapshotLayer.contents = image
        snapshotLayer.isHidden = false
        engineHostLayer.isHidden = true
        CATransaction.commit()
    }

    /// Hides the static snapshot layer and reveals the live engine host layer.
    public func clearSnapshot() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        engineHostLayer.isHidden = false
        snapshotLayer.isHidden = true
        snapshotLayer.contents = nil
        CATransaction.commit()
    }

    /// Sets optional dimming overlay (`0.0` removes the overlay completely to keep WindowServer compositing opaque).
    public func setDimmingOpacity(_ opacity: Double) {
        let clamped = min(max(opacity, 0.0), 0.9)
        currentDimmingOpacity = clamped

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if clamped <= 0.001 {
            dimmingLayer?.removeFromSuperlayer()
            dimmingLayer = nil
        } else {
            let layer: CALayer
            if let existing = dimmingLayer {
                layer = existing
            } else {
                let created = CALayer()
                created.backgroundColor = CGColor.black
                created.frame = contentView?.layer?.bounds ?? .zero
                contentView?.layer?.addSublayer(created)
                dimmingLayer = created
                layer = created
            }
            layer.opacity = Float(clamped)
            layer.frame = contentView?.layer?.bounds ?? .zero
        }
        CATransaction.commit()
    }
}
