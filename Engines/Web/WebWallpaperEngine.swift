import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import WebKit

/// Shared pool that deduplicates `WKWebView` instances when multiple displays load the exact same URL.
///
/// - The primary display hosts the live `WKWebView` directly inside its desktop window.
/// - Additional displays sharing the same URL attach a lightweight mirror `CALayer` updated from the
///   single `WKWebView` instead of spawning duplicate WebKit helper processes.
/// - When the last display using a URL tears down (e.g., on extended pause), the `WKWebView` is
///   destroyed cleanly to reclaim helper-process memory.
@MainActor
final class SharedWebWallpaperPool {
    static let shared = SharedWebWallpaperPool()

    final class Entry {
        let urlKey: String
        let webView: WKWebView
        let primaryToken: UUID
        weak var primaryHostView: NSView?
        var mirrorLayers: [UUID: CALayer] = [:]
        var pausedTokens: Set<UUID> = []
        var activeTokens: Set<UUID> = []
        var mirrorTimer: Timer?
        var targetFPS: Float

        init(urlKey: String, webView: WKWebView, primaryToken: UUID, primaryHostView: NSView, targetFPS: Float) {
            self.urlKey = urlKey
            self.webView = webView
            self.primaryToken = primaryToken
            self.primaryHostView = primaryHostView
            self.activeTokens = [primaryToken]
            self.targetFPS = targetFPS
        }
    }

    private var entries: [String: Entry] = [:]

    private init() {}

    /// Attaches a display (`token`) to a shared `WKWebView` for `url`.
    /// Returns the `WKWebView` (owned by the pool) and whether this display is a mirror rather than primary host.
    func acquire(
        url: URL,
        token: UUID,
        hostLayer: CALayer,
        targetFPS: Float,
        isMuted: Bool
    ) -> (webView: WKWebView, isMirror: Bool, mirrorLayer: CALayer?) {
        let key = url.absoluteString

        if let existing = entries[key] {
            existing.activeTokens.insert(token)
            let mirror = CALayer()
            mirror.frame = hostLayer.bounds
            mirror.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            mirror.isOpaque = true
            mirror.backgroundColor = CGColor.black
            mirror.contentsGravity = .resizeAspectFill

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hostLayer.addSublayer(mirror)
            CATransaction.commit()

            existing.mirrorLayers[token] = mirror
            startMirrorTimerIfNeeded(for: existing)
            updateEffectiveVisibility(for: existing)
            return (existing.webView, true, mirror)
        }

        // Create a single WKWebView with rAF FPS throttle & visibility shims injected at document start.
        let userContentController = WKUserContentController()
        let bootstrap = WKUserScript(
            source: WebWallpaperScripts.bootstrapScript(initialFPS: targetFPS, initiallyMuted: isMuted),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        userContentController.addUserScript(bootstrap)

        let config = WKWebViewConfiguration()
        config.userContentController = userContentController
        config.mediaTypesRequiringUserActionForPlayback = []
        config.suppressesIncrementalRendering = false

        let webView = WKWebView(frame: hostLayer.bounds, configuration: config)
        webView.autoresizingMask = [.width, .height]
        webView.setValue(false, forKey: "drawsBackground")

        if let hostView = hostLayer.superlayer?.delegate as? NSView {
            webView.frame = hostView.bounds
            hostView.addSubview(webView)
        } else {
            // Fallback: attach webView's backing layer directly if hostLayer has no NSView delegate.
            webView.wantsLayer = true
            if let webLayer = webView.layer {
                webLayer.frame = hostLayer.bounds
                webLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
                hostLayer.addSublayer(webLayer)
            }
        }

        if url.isFileURL {
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            webView.load(URLRequest(url: url))
        }

        let hostView = (hostLayer.superlayer?.delegate as? NSView) ?? NSView(frame: hostLayer.bounds)
        let entry = Entry(
            urlKey: key,
            webView: webView,
            primaryToken: token,
            primaryHostView: hostView,
            targetFPS: targetFPS
        )
        entries[key] = entry
        return (webView, false, nil)
    }

    func setPaused(_ paused: Bool, url: URL, token: UUID) {
        guard let entry = entries[url.absoluteString] else { return }
        if paused {
            entry.pausedTokens.insert(token)
        } else {
            entry.pausedTokens.remove(token)
        }
        updateEffectiveVisibility(for: entry)
    }

    func updateFPS(_ fps: Float, url: URL) {
        guard let entry = entries[url.absoluteString] else { return }
        entry.targetFPS = fps
        entry.webView.evaluateJavaScript(WebWallpaperScripts.setFPSScript(fps), completionHandler: nil)
    }

    func updateAudio(muted: Bool, volume: Float, url: URL) {
        guard let entry = entries[url.absoluteString] else { return }
        entry.webView.evaluateJavaScript(WebWallpaperScripts.setAudioScript(muted: muted, volume: volume), completionHandler: nil)
    }

    func captureSnapshot(url: URL) async -> CGImage? {
        guard let entry = entries[url.absoluteString] else { return nil }
        return await withCheckedContinuation { continuation in
            let config = WKSnapshotConfiguration()
            entry.webView.takeSnapshot(with: config) { image, _ in
                let cgImage = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                continuation.resume(returning: cgImage)
            }
        }
    }

    func release(url: URL, token: UUID) {
        let key = url.absoluteString
        guard let entry = entries[key] else { return }

        entry.activeTokens.remove(token)
        entry.pausedTokens.remove(token)

        if let mirror = entry.mirrorLayers.removeValue(forKey: token) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            mirror.removeFromSuperlayer()
            CATransaction.commit()
        }

        if entry.mirrorLayers.isEmpty {
            entry.mirrorTimer?.invalidate()
            entry.mirrorTimer = nil
        }

        if entry.activeTokens.isEmpty {
            // Reclaim WebKit helper-process memory completely.
            entry.mirrorTimer?.invalidate()
            entry.mirrorTimer = nil
            entry.webView.stopLoading()
            entry.webView.configuration.userContentController.removeAllUserScripts()
            entry.webView.loadHTMLString("", baseURL: nil)
            entry.webView.removeFromSuperview()
            entry.webView.layer?.removeFromSuperlayer()
            entries.removeValue(forKey: key)
        } else {
            updateEffectiveVisibility(for: entry)
        }
    }

    private func updateEffectiveVisibility(for entry: Entry) {
        let allPaused = entry.activeTokens.isSubset(of: entry.pausedTokens)
        entry.webView.evaluateJavaScript(WebWallpaperScripts.setHiddenScript(allPaused), completionHandler: nil)
        if allPaused {
            entry.mirrorTimer?.invalidate()
            entry.mirrorTimer = nil
        } else if !entry.mirrorLayers.isEmpty {
            startMirrorTimerIfNeeded(for: entry)
        }
    }

    private func startMirrorTimerIfNeeded(for entry: Entry) {
        guard entry.mirrorTimer == nil, !entry.mirrorLayers.isEmpty else { return }
        // Mirror updates run at a gentle capped cadence (max 10 fps) to keep snapshot overhead minimal.
        let mirrorFPS = min(10.0, max(2.0, Double(entry.targetFPS) * 0.33))
        let interval = 1.0 / mirrorFPS
        let urlKey = entry.urlKey
        entry.mirrorTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in
            Task { @MainActor in
                guard let currentEntry = SharedWebWallpaperPool.shared.entries[urlKey],
                      !currentEntry.mirrorLayers.isEmpty else { return }
                let config = WKSnapshotConfiguration()
                currentEntry.webView.takeSnapshot(with: config) { image, _ in
                    guard let cgImage = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    for layer in currentEntry.mirrorLayers.values {
                        layer.contents = cgImage
                    }
                    CATransaction.commit()
                }
            }
        }
    }
}

/// `WKWebView`-backed wallpaper engine with rAF FPS throttling, `document.hidden` mirroring,
/// multi-display URL deduplication, and full WebKit teardown on extended pause.
@MainActor
public final class WebWallpaperEngine: WallpaperEngine {
    private let token = UUID()
    private var activeURL: URL?
    private weak var webView: WKWebView?
    private var isMirror: Bool = false
    private var mirrorLayer: CALayer?
    private var targetFPS: Float = 30.0

    public init() {}

    public func start(in hostLayer: CALayer, configuration: WallpaperRenderConfiguration) async throws {
        teardown()

        let url = configuration.mediaURL
        self.activeURL = url
        self.targetFPS = configuration.targetFPS

        let acquired = SharedWebWallpaperPool.shared.acquire(
            url: url,
            token: token,
            hostLayer: hostLayer,
            targetFPS: configuration.targetFPS,
            isMuted: configuration.isMuted
        )
        self.webView = acquired.webView
        self.isMirror = acquired.isMirror
        self.mirrorLayer = acquired.mirrorLayer
    }

    public func pause() {
        guard let activeURL else { return }
        SharedWebWallpaperPool.shared.setPaused(true, url: activeURL, token: token)
    }

    public func resume(atRate rate: Float) {
        guard let activeURL else { return }
        SharedWebWallpaperPool.shared.setPaused(false, url: activeURL, token: token)
        SharedWebWallpaperPool.shared.updateFPS(targetFPS * max(0.25, rate), url: activeURL)
    }

    public func setPlaybackRate(_ rate: Float) {
        guard let activeURL else { return }
        SharedWebWallpaperPool.shared.updateFPS(targetFPS * max(0.25, rate), url: activeURL)
    }

    public func setAudio(muted: Bool, volume: Float) {
        guard let activeURL else { return }
        SharedWebWallpaperPool.shared.updateAudio(muted: muted, volume: volume, url: activeURL)
    }

    public func setFillMode(_ fillMode: WallpaperFillMode) {
        guard let mirrorLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch fillMode {
        case .fill: mirrorLayer.contentsGravity = .resizeAspectFill
        case .fit: mirrorLayer.contentsGravity = .resizeAspect
        case .stretch: mirrorLayer.contentsGravity = .resize
        }
        CATransaction.commit()
    }

    public func setRetinaScale(useNativeRetinaScale: Bool, backingScaleFactor: CGFloat) {
        // WKWebView manages its own backing scale via its hosting NSWindow.
    }

    public func updateBounds(_ bounds: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !isMirror {
            webView?.frame = bounds
        }
        mirrorLayer?.frame = bounds
        CATransaction.commit()
    }

    public func captureSnapshot() async -> CGImage? {
        guard let activeURL else { return nil }
        return await SharedWebWallpaperPool.shared.captureSnapshot(url: activeURL)
    }

    public func teardown() {
        if let activeURL {
            SharedWebWallpaperPool.shared.release(url: activeURL, token: token)
        }
        activeURL = nil
        webView = nil
        mirrorLayer = nil
        isMirror = false
    }
}
