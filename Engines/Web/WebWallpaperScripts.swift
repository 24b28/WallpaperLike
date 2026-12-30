import Foundation

/// Generates injected JavaScript shims for `WebWallpaperEngine`.
///
/// Shims injected at `.atDocumentStart`:
/// 1. `requestAnimationFrame` FPS throttling (default 30 fps) to prevent WebGL/Canvas wallpapers from
///    pegging 120Hz ProMotion displays.
/// 2. `document.hidden` / `document.visibilityState` mirroring + `visibilitychange` event dispatch
///    so web pages pause animations when WallpaperLike pauses them.
public enum WebWallpaperScripts {
    /// Clamps target FPS into a sensible range `[5, 60]`.
    public static func clampedFPS(_ fps: Float) -> Int {
        Int(min(max(fps.rounded(), 5), 60))
    }

    /// Returns the combined `.atDocumentStart` bootstrap script.
    public static func bootstrapScript(initialFPS: Float = 30.0, initiallyMuted: Bool = true) -> String {
        let fps = clampedFPS(initialFPS)
        let muteFlag = initiallyMuted ? "true" : "false"
        return """
        (function() {
            'use strict';
            if (window.__wallpaperLikeInstalled) { return; }
            window.__wallpaperLikeInstalled = true;

            // 1. Visibility mirroring shim
            var wlHidden = false;
            try {
                Object.defineProperty(document, 'hidden', {
                    configurable: true,
                    get: function() { return wlHidden; }
                });
                Object.defineProperty(document, 'visibilityState', {
                    configurable: true,
                    get: function() { return wlHidden ? 'hidden' : 'visible'; }
                });
            } catch (_) {}

            // 2. requestAnimationFrame FPS throttling shim
            var nativeRAF = window.requestAnimationFrame.bind(window);
            var nativeCancelRAF = window.cancelAnimationFrame.bind(window);
            var targetIntervalMs = 1000 / \(fps);
            var lastTick = 0;
            var pendingCallbacks = new Map();
            var nextHandle = 1;
            var scheduled = false;

            function flush(now) {
                scheduled = false;
                if (wlHidden) { return; }
                if (now - lastTick + 0.5 < targetIntervalMs) {
                    if (pendingCallbacks.size > 0 && !scheduled) {
                        scheduled = true;
                        nativeRAF(flush);
                    }
                    return;
                }
                lastTick = now;
                var batch = Array.from(pendingCallbacks.entries());
                pendingCallbacks.clear();
                for (var i = 0; i < batch.length; i++) {
                    try { batch[i][1](now); } catch (_) {}
                }
            }

            window.requestAnimationFrame = function(cb) {
                var id = nextHandle++;
                pendingCallbacks.set(id, cb);
                if (!wlHidden && !scheduled) {
                    scheduled = true;
                    nativeRAF(flush);
                }
                return id;
            };

            window.cancelAnimationFrame = function(id) {
                pendingCallbacks.delete(id);
                nativeCancelRAF(id);
            };

            window.__wallpaperLikeSetFPS = function(newFPS) {
                var clamped = Math.max(5, Math.min(60, Number(newFPS) || 30));
                targetIntervalMs = 1000 / clamped;
            };

            window.__wallpaperLikeSetHidden = function(hidden) {
                var next = Boolean(hidden);
                if (next === wlHidden) { return; }
                wlHidden = next;
                try {
                    document.dispatchEvent(new Event('visibilitychange'));
                } catch (_) {}
                if (!wlHidden && pendingCallbacks.size > 0 && !scheduled) {
                    scheduled = true;
                    nativeRAF(flush);
                }
            };

            // 3. Best-effort audio muting for HTML5 <video>/<audio> elements
            window.__wallpaperLikeMuted = \(muteFlag);
            window.__wallpaperLikeSetAudio = function(muted, volume) {
                window.__wallpaperLikeMuted = Boolean(muted);
                var vol = Math.max(0, Math.min(1, Number(volume) || 0));
                var media = document.querySelectorAll('audio, video');
                for (var i = 0; i < media.length; i++) {
                    media[i].muted = window.__wallpaperLikeMuted;
                    media[i].volume = window.__wallpaperLikeMuted ? 0 : vol;
                }
            };
        })();
        """
    }

    public static func setHiddenScript(_ hidden: Bool) -> String {
        "window.__wallpaperLikeSetHidden && window.__wallpaperLikeSetHidden(\(hidden ? "true" : "false"));"
    }

    public static func setFPSScript(_ fps: Float) -> String {
        "window.__wallpaperLikeSetFPS && window.__wallpaperLikeSetFPS(\(clampedFPS(fps)));"
    }

    public static func setAudioScript(muted: Bool, volume: Float) -> String {
        let clampedVol = min(max(volume, 0.0), 1.0)
        return "window.__wallpaperLikeSetAudio && window.__wallpaperLikeSetAudio(\(muted ? "true" : "false"), \(clampedVol));"
    }
}
